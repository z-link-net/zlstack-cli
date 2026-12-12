//! `--watch-diff` 的增量引擎。
//!
//! 为什么需要它：`--watch` 每轮把全量 JSON 糊在屏幕上，运维要在两屏之间用肉眼找差异；
//! 而真正想知道的只有一件事——「这 5 秒里哪个计数器动了、动多快」。
//!
//! 本模块只做两件事，且都是纯函数：
//!   1. 把 JSON 扁平化成 `点分路径 → 数值` 的叶子表（字符串/null 不参与增量，只计数）；
//!   2. 与上一轮叶子表比对，产出变化条目（含速率），并显式报告「新出现」与「已消失」的字段。
//!
//! 关键纪律：首轮没有基线，绝不把「未知增量」打印成 `+0`；解析失败时保留旧基线并说明，
//! 而不是静默重置——否则下一轮的增量会拿一份不存在的基线来算。
const std = @import("std");
const out = @import("output.zig");
const format = @import("format.zig");

/// JSON 递归上限：远超实际深度，只为挡住异常输入造成的栈耗尽。
const MAX_DEPTH: usize = 32;

/// 数值叶子值：保留 i64 精确整数，避免超过 2^53 的累计计数器转 f64 后吞掉单位增量。
pub const NumericValue = union(enum) {
    int: i64,
    float: f64,

    pub fn toFloat(self: NumericValue) f64 {
        return switch (self) {
            .int => |x| @floatFromInt(x),
            .float => |f| f,
        };
    }
};

/// 一条数值叶子。path 形如 `data.hw_rings.tx`、数组段为 `lanes[0].depth`。
pub const Leaf = struct {
    path: []const u8,
    value: NumericValue,
};

/// 扁平化结果。`skipped` = 非数值（字符串/null/超深）字段数，用于说明「为何它们不出现」。
pub const Flat = struct {
    leaves: []Leaf,
    skipped: usize = 0,
};

fn addLeaf(allocator: std.mem.Allocator, list: *std.ArrayList(Leaf), skipped: *usize, path: []const u8, value: NumericValue) !void {
    if (path.len == 0) {
        skipped.* += 1; // 根标量没有可命名的路径：并入「不可比」，不生成空前缀条目
        return;
    }
    const duped = try allocator.dupe(u8, path);
    errdefer allocator.free(duped);
    try list.append(allocator, .{ .path = duped, .value = value });
}

fn walk(allocator: std.mem.Allocator, list: *std.ArrayList(Leaf), skipped: *usize, prefix: []const u8, value: std.json.Value, depth: usize) !void {
    if (depth > MAX_DEPTH) {
        skipped.* += 1;
        return;
    }
    switch (value) {
        .integer => |x| try addLeaf(allocator, list, skipped, prefix, .{ .int = x }),
        .float => |x| try addLeaf(allocator, list, skipped, prefix, .{ .float = x }),
        .number_string => |s| {
            if (std.fmt.parseInt(i64, s, 10)) |x| {
                try addLeaf(allocator, list, skipped, prefix, .{ .int = x });
            } else |_| if (std.fmt.parseFloat(f64, s)) |f| {
                try addLeaf(allocator, list, skipped, prefix, .{ .float = f });
            } else |_| {
                skipped.* += 1;
            }
        },
        .bool => |b| try addLeaf(allocator, list, skipped, prefix, .{ .int = if (b) 1 else 0 }),
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |e| {
                const seg = if (prefix.len == 0)
                    try allocator.dupe(u8, e.key_ptr.*)
                else if (e.key_ptr.*.len > 0 and e.key_ptr.*[0] == '[')
                    try allocator.dupe(u8, e.key_ptr.*) // 空键生成的 `[]`：不叠出 `..[]`
                else
                    try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, e.key_ptr.* });
                defer allocator.free(seg);
                try walk(allocator, list, skipped, seg, e.value_ptr.*, depth + 1);
            }
        },
        .array => |arr| {
            for (arr.items, 0..) |item, i| {
                const seg = try std.fmt.allocPrint(allocator, "{s}[{d}]", .{ prefix, i });
                defer allocator.free(seg);
                try walk(allocator, list, skipped, seg, item, depth + 1);
            }
        },
        // 字符串 / null：不是计数器，不参与增量（由调用方说明「非数值字段 N 个」）
        else => skipped.* += 1,
    }
}

/// 扁平化一段 JSON 文本（对象/数组都接受）。所有 path 由 allocator 分配，调用方整表释放。
pub fn flatten(allocator: std.mem.Allocator, json_text: []const u8) !Flat {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
    defer parsed.deinit();
    return flattenValue(allocator, parsed.value);
}

fn flattenValue(allocator: std.mem.Allocator, value: std.json.Value) !Flat {
    var list = std.ArrayList(Leaf).empty;
    errdefer {
        for (list.items) |l| allocator.free(l.path);
        list.deinit(allocator);
    }
    var skipped: usize = 0;
    try walk(allocator, &list, &skipped, "", value, 0);
    const leaves = try list.toOwnedSlice(allocator);
    return .{ .leaves = leaves, .skipped = skipped };
}

pub fn freeLeaves(allocator: std.mem.Allocator, leaves: []Leaf) void {
    for (leaves) |l| allocator.free(l.path);
    allocator.free(leaves);
}

/// 疑似「坏消息计数器」的名字片段：命中且增量为正时高亮，避免在大表里被划过去。
const ALARM_SUBSTRINGS = [_][]const u8{
    "drop", "droppe",  "loss",  "fail",    "error",        "overflow", "underflow",
    "full", "discard", "retry", "timeout", "backpressure", "pressure", "violation",
};

pub fn isAlarmField(path: []const u8) bool {
    for (ALARM_SUBSTRINGS) |frag| {
        if (std.mem.indexOf(u8, path, frag) != null) return true;
    }
    return false;
}

/// 一条变化（或新出现/已消失）的记录。
pub const Entry = struct {
    path: []const u8,
    prev: f64,
    cur: f64,
    delta: f64,
    delta_int: ?i128 = null,
    per_sec: f64,
    kind: Kind,

    pub const Kind = enum { increased, decreased, appeared, vanished };
};

fn byMagnitude(_: void, a: Entry, b: Entry) bool {
    return @abs(a.delta) > @abs(b.delta);
}

/// 比较快照，成功后由调用方替换基线。
/// 返回按 |Δ| 降序排列的变化条目；`unchanged` 输出未变化项数。
/// 分配器用于条目 path 的复制（与 leaves 同一 allocator，由调用方统一回收）。
pub fn diff(
    allocator: std.mem.Allocator,
    prev_map: *const std.StringHashMap(NumericValue),
    leaves: []const Leaf,
    interval: f64,
    unchanged: *usize,
) ![]Entry {
    var list = std.ArrayList(Entry).empty;
    errdefer {
        for (list.items) |e| allocator.free(e.path);
        list.deinit(allocator);
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    for (leaves) |l| {
        try seen.put(l.path, {});
        if (prev_map.get(l.path)) |base| {
            var delta_int: ?i128 = null;
            const d: f64 = if (base == .int and l.value == .int) blk: {
                const di = @as(i128, l.value.int) - @as(i128, base.int);
                if (di == 0) {
                    unchanged.* += 1;
                    continue;
                }
                delta_int = di;
                break :blk @floatFromInt(di);
            } else blk: {
                const df = l.value.toFloat() - base.toFloat();
                if (df == 0) {
                    unchanged.* += 1;
                    continue;
                }
                break :blk df;
            };
            const duped = try allocator.dupe(u8, l.path);
            errdefer allocator.free(duped);
            try list.append(allocator, .{
                .path = duped,
                .prev = base.toFloat(),
                .cur = l.value.toFloat(),
                .delta = d,
                .delta_int = delta_int,
                .per_sec = d / interval,
                .kind = if (d > 0) .increased else .decreased,
            });
        } else {
            const duped = try allocator.dupe(u8, l.path);
            errdefer allocator.free(duped);
            try list.append(allocator, .{
                .path = duped,
                .prev = std.math.nan(f64),
                .cur = l.value.toFloat(),
                .delta = 0, // 无基线：增量未知，绝不印成 +0
                .per_sec = 0,
                .kind = .appeared,
            });
        }
    }

    // 上一轮有、本轮消失：字段下线必须显式可见。
    var pit = prev_map.iterator();
    while (pit.next()) |e| {
        if (seen.contains(e.key_ptr.*)) continue;
        const duped = try allocator.dupe(u8, e.key_ptr.*);
        errdefer allocator.free(duped);
        try list.append(allocator, .{
            .path = duped,
            .prev = e.value_ptr.*.toFloat(),
            .cur = std.math.nan(f64),
            .delta = 0,
            .per_sec = 0,
            .kind = .vanished,
        });
    }

    std.mem.sort(Entry, list.items, {}, byMagnitude);
    return list.toOwnedSlice(allocator);
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| allocator.free(e.path);
    allocator.free(entries);
}

pub const Sample = struct {
    sock: []const u8,
    pid: ?u64,
    monotonic_ns: u64,
};

const Snapshot = struct {
    sample: Sample,
    flat: Flat,
    values: std.StringHashMap(NumericValue),

    fn init(allocator: std.mem.Allocator, data: std.json.Value, sample: Sample) !Snapshot {
        const flat = try flattenValue(allocator, data);
        errdefer freeLeaves(allocator, flat.leaves);
        var values = std.StringHashMap(NumericValue).init(allocator);
        errdefer values.deinit();
        try values.ensureTotalCapacity(@intCast(flat.leaves.len));
        for (flat.leaves) |leaf| values.putAssumeCapacity(leaf.path, leaf.value);
        const sock = try allocator.dupe(u8, sample.sock);
        return .{ .sample = .{ .sock = sock, .pid = sample.pid, .monotonic_ns = sample.monotonic_ns }, .flat = flat, .values = values };
    }

    fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        self.values.deinit();
        freeLeaves(allocator, self.flat.leaves);
        allocator.free(self.sample.sock);
    }
};

pub const State = struct {
    allocator: std.mem.Allocator,
    prev: ?Snapshot = null,
    rounds: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *State) void {
        if (self.prev) |*prev| prev.deinit(self.allocator);
        self.prev = null;
    }

    fn takeSnapshot(self: *State, next: Snapshot) void {
        self.deinit();
        self.prev = next;
        self.rounds += 1;
    }
};

/// 仅在本轮比较成功时替换基线。身份不可确认或改变时重新建立基线。
pub fn renderRound(self: *State, data: std.json.Value, sample: Sample, limit: usize) !void {
    var next = try Snapshot.init(self.allocator, data, sample);
    errdefer next.deinit(self.allocator);
    if (next.flat.leaves.len == 0) return error.EmptySnapshot;

    const before = if (self.prev) |*prev| prev else null;
    const same_instance = if (before) |prev|
        sample.pid != null and sample.pid == prev.sample.pid and std.mem.eql(u8, sample.sock, prev.sample.sock)
    else
        false;
    if (!same_instance or sample.monotonic_ns <= before.?.sample.monotonic_ns) {
        const json_text = try std.json.Stringify.valueAlloc(self.allocator, data, .{});
        defer self.allocator.free(json_text);
        self.takeSnapshot(next);
        out.print("{s}[watch-diff] 第 {d} 轮：全量快照作为基线{s}\n", .{
            format.ansi(.dim), self.rounds, format.ansi(.reset),
        });
        out.print("{s}\n", .{json_text});
        return;
    }

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const elapsed_ns: f64 = @floatFromInt(sample.monotonic_ns - before.?.sample.monotonic_ns);
    const interval = elapsed_ns / std.time.ns_per_s;
    var unchanged: usize = 0;
    const entries = try diff(arena.allocator(), &before.?.values, next.flat.leaves, interval, &unchanged);
    const skipped = next.flat.skipped;
    self.takeSnapshot(next);

    out.print("{s}[watch-diff] 第 {d} 轮增量（间隔 {d:.3}s，仅列变化项；Δ 为与上一轮的差值）{s}\n", .{
        format.ansi(.bold), self.rounds, interval, format.ansi(.reset),
    });

    if (entries.len == 0) {
        out.print("  {s}本轮无任何数值变化（共 {d} 项持平）{s}\n", .{ format.ansi(.dim), unchanged, format.ansi(.reset) });
    }

    var shown: usize = 0;
    var alarms: usize = 0;
    for (entries) |e| {
        if (shown >= limit) break;
        shown += 1;
        const alarming = switch (e.kind) {
            .increased => isAlarmField(e.path) and e.delta > 0,
            else => false,
        };
        if (alarming) alarms += 1;
        const color = if (alarming)
            format.ansi(.red)
        else switch (e.kind) {
            .increased => format.ansi(.green),
            .decreased => format.ansi(.cyan),
            .appeared => format.ansi(.yellow),
            .vanished => format.ansi(.magenta),
        };
        const mark = switch (e.kind) {
            .increased => "▲",
            .decreased => "▼",
            .appeared => "✚ 新字段",
            .vanished => "✁ 字段消失",
        };
        const tail: []const u8 = if (alarming) "  ⚠ 计数增长" else "";
        switch (e.kind) {
            .increased, .decreased => out.print("  {s}{s} {s:<44}{s} {s}Δ{d:.0}{s}  ({d:.0} → {d:.0}; {d:.1}/s){s}{s}{s}\n", .{
                color,               mark,      e.path,              format.ansi(.reset),
                format.ansi(.bold),  e.delta,   format.ansi(.reset), e.prev,
                e.cur,               e.per_sec, format.ansi(.reset), tail,
                format.ansi(.reset),
            }),
            .appeared => out.print("  {s}{s} {s:<44}{s} 当前 {d:.1}（无基线，增量未知）\n", .{
                color, mark, e.path, format.ansi(.reset), e.cur,
            }),
            .vanished => out.print("  {s}{s} {s:<44}{s} 上轮 {d:.1} → 本轮不再下发\n", .{
                color, mark, e.path, format.ansi(.reset), e.prev,
            }),
        }
    }
    if (entries.len > shown) {
        out.print("  {s}其余 {d} 项变化未列出（按 |Δ| 降序截断，上限 {d}）{s}\n", .{
            format.ansi(.dim), entries.len - shown, limit, format.ansi(.reset),
        });
    }
    out.print("  {s}持平 {d} 项；非数值字段 {d} 项不参与增量{s}\n\n", .{
        format.ansi(.dim), unchanged, skipped, format.ansi(.reset),
    });
    if (alarms > 0) {
        out.err("{s}[watch-diff] 本轮有 {d} 个丢包/错误类计数器在增长{s}\n", .{ format.ansi(.red), alarms, format.ansi(.reset) });
    }
}

// ============================================================================
// 纯函数用例：不触碰 daemon，只喂 JSON 串
// ============================================================================

test "watch_diff: flatten 只收数值叶子，数组带下标路径" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const flat = try flatten(allocator,
        \\{"a":1,"b":{"c":2.5,"d":"str","e":null,"f":true},"g":[{"depth":3},{"depth":0}]}
    );
    defer freeLeaves(allocator, flat.leaves);

    try testing.expectEqual(@as(usize, 2), flat.skipped); // "str" + null
    var map = std.StringHashMap(NumericValue).init(allocator);
    defer map.deinit();
    for (flat.leaves) |l| try map.put(l.path, l.value);

    try testing.expectEqual(@as(f64, 1), map.get("a").?.toFloat());
    try testing.expectEqual(@as(f64, 2.5), map.get("b.c").?.toFloat());
    try testing.expectEqual(@as(f64, 1), map.get("b.f").?.toFloat());
    try testing.expectEqual(@as(f64, 3), map.get("g[0].depth").?.toFloat());
    try testing.expectEqual(@as(f64, 0), map.get("g[1].depth").?.toFloat());
    try testing.expectEqual(@as(?NumericValue, null), map.get("b.d"));
    try testing.expectEqual(@as(?NumericValue, null), map.get("b.e"));
}

test "watch_diff: diff 报告增减/新增/消失，且不把无基线写成 +0" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var prev = std.StringHashMap(NumericValue).init(allocator);
    defer prev.deinit();
    try prev.put("drops", .{ .int = 10 });
    try prev.put("qdepth", .{ .int = 5 });
    try prev.put("gone", .{ .int = 7 });

    const flat = try flatten(allocator,
        \\{"drops":35,"qdepth":2,"fresh":100}
    );
    defer freeLeaves(allocator, flat.leaves);

    var unchanged: usize = 0;
    const entries = try diff(allocator, &prev, flat.leaves, 5, &unchanged);
    defer freeEntries(allocator, entries);

    try testing.expectEqual(@as(usize, 0), unchanged);
    // |Δ| 降序：drops(+25) > qdepth(-3) > fresh(vanished/appeared 都是 0)
    try testing.expectEqual(@as(usize, 4), entries.len);
    try testing.expectEqualStrings("drops", entries[0].path);
    try testing.expectEqual(Entry.Kind.increased, entries[0].kind);
    try testing.expectApproxEqAbs(@as(f64, 25), entries[0].delta, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 5), entries[0].per_sec, 0.001);
    try testing.expectEqualStrings("qdepth", entries[1].path);
    try testing.expectEqual(Entry.Kind.decreased, entries[1].kind);

    var fresh_seen = false;
    var gone_seen = false;
    for (entries) |e| {
        if (e.kind == .appeared) {
            fresh_seen = true;
            try testing.expectEqualStrings("fresh", e.path);
            try testing.expectEqual(@as(f64, 0), e.delta); // 无基线 → 增量未知，用 0 表示「不宣称」
            try testing.expect(std.math.isNan(e.prev));
        }
        if (e.kind == .vanished) {
            gone_seen = true;
            try testing.expectEqualStrings("gone", e.path);
            try testing.expect(std.math.isNan(e.cur));
        }
    }
    try testing.expect(fresh_seen);
    try testing.expect(gone_seen);

    try testing.expectEqual(@as(i64, 10), prev.get("drops").?.int);
    try testing.expectEqual(@as(i64, 7), prev.get("gone").?.int);
}

test "watch_diff: 超过 2^53 的整数增量不丢精度" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const base_val: i64 = (@as(i64, 1) << 53) + 100;

    var prev = std.StringHashMap(NumericValue).init(allocator);
    defer prev.deinit();
    try prev.put("packets", .{ .int = base_val });

    var buf: [128]u8 = undefined;
    const json_str = try std.fmt.bufPrint(&buf, "{{\"packets\":{d}}}", .{base_val + 1});
    const flat = try flatten(allocator, json_str);
    defer freeLeaves(allocator, flat.leaves);

    var unchanged: usize = 0;
    const entries = try diff(allocator, &prev, flat.leaves, 1, &unchanged);
    defer freeEntries(allocator, entries);

    try testing.expectEqual(@as(usize, 0), unchanged);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(Entry.Kind.increased, entries[0].kind);
    try testing.expectEqual(@as(?i128, 1), entries[0].delta_int);
}

test "watch_diff: 持平项不计入变化，重复轮次幂等" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var prev = std.StringHashMap(NumericValue).init(allocator);
    defer prev.deinit();
    try prev.put("x", .{ .int = 3 });

    const flat = try flatten(allocator, "{\"x\":3,\"y\":1}");
    defer freeLeaves(allocator, flat.leaves);

    var unchanged: usize = 0;
    const entries = try diff(allocator, &prev, flat.leaves, 2, &unchanged);
    defer freeEntries(allocator, entries);
    try testing.expectEqual(@as(usize, 1), unchanged);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(Entry.Kind.appeared, entries[0].kind);
}

test "watch_diff: isAlarmField 命中坏消息计数器，不误伤普通字段" {
    const testing = std.testing;
    try testing.expect(isAlarmField("stats.rx_dropped"));
    try testing.expect(isAlarmField("health.pressure"));
    try testing.expect(isAlarmField("proto.tx_push_fail"));
    try testing.expect(!isAlarmField("stats.rx_packets"));
    try testing.expect(!isAlarmField("rings.tx"));
}

// 渲染入口不碰 daemon，但必须参与语义分析：Zig 惰性编译下，没被任何 test 引用的函数
// 连格式串参数个数错都不会报（历史上正是这个盲区让 `zig build test` 全绿而 `zig build` 红）。
test "watch_diff: renderRound 强制参与编译" {
    _ = &renderRound;
}

test "watch_diff: keeps owned keys across rounds and resets for a new daemon" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var state = State.init(allocator);
    defer state.deinit();

    var sample = Sample{ .sock = "/tmp/mgmt.sock", .pid = 42, .monotonic_ns = std.time.ns_per_s };
    try out.beginCapture(allocator);
    defer if (out.endCapture()) |captured| allocator.free(captured);
    for ([_][]const u8{ "{\"old\":9}", "{\"fresh\":10}", "{}", "{\"fresh\":15}" }, 0..) |json, i| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        sample.monotonic_ns = @as(u64, i + 1) * std.time.ns_per_s;
        if (i == 2) {
            try testing.expectError(error.EmptySnapshot, renderRound(&state, parsed.value, sample, 10));
            try testing.expectEqual(@as(u64, 2 * std.time.ns_per_s), state.prev.?.sample.monotonic_ns);
        } else {
            try renderRound(&state, parsed.value, sample, 10);
        }
    }
    try testing.expectEqual(@as(i64, 15), state.prev.?.values.get("fresh").?.int);
    try testing.expect(!state.prev.?.values.contains("old"));

    const restarted = try std.json.parseFromSlice(std.json.Value, allocator, "{\"fresh\":1}", .{});
    defer restarted.deinit();
    sample.pid = 43;
    sample.monotonic_ns += std.time.ns_per_s;
    try renderRound(&state, restarted.value, sample, 10);

    const captured = out.endCapture() orelse return error.CaptureFailed;
    defer allocator.free(captured);
    try testing.expect(std.mem.indexOf(u8, captured, "间隔 2.000s") != null);
    try testing.expect(std.mem.indexOf(u8, captured, "2.5/s") != null);
    try testing.expect(std.mem.indexOf(u8, captured, "第 4 轮：全量快照作为基线") != null);
}
