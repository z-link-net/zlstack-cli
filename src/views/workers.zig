//! Worker/Shard 分流均衡透视。
//!
//! 数据源：daemon `show workers`（文本表格：SHARD/QUEUE/LOAD/RX_PKTS/TX_PKTS）。
//! daemon 侧无 workers-json，因此 JSON 模式由本视图把同一张表结构化（键名固定）。
//! 纪律：解析失败的行直接丢弃，绝不把表头或半行当数据；daemon 不可达时 fail-closed。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

/// 单行 shard 负载（列顺序与 daemon `show workers` 一致）。
pub const ShardRow = struct {
    worker: u64 = 0,
    queue: u64 = 0,
    load: u64 = 0,
    rx_frames: u64 = 0,
    tx_frames: u64 = 0,
};

/// 均衡度分析结果。
pub const LoadSkew = struct {
    shards: usize = 0,
    total_load: u64 = 0,
    max_load: u64 = 0,
    min_load: u64 = 0,
    mean_load: f64 = 0,
    /// 最热 shard 相对均值的偏离百分比（0 = 完全均衡）
    skew_pct: f64 = 0,
    /// 明显偏斜：最热 shard 负载超过均值 2 倍（RSS/steering 需要复核）
    imbalanced: bool = false,
    /// 存在空转 shard（其它 shard 有负载而它为 0）
    idle_shard: bool = false,

    pub fn valid(self: LoadSkew) bool {
        return self.shards > 0;
    }
};

/// 解析 daemon `show workers` 文本表。跳过表头与非数字行；列数不足的行丢弃。
pub fn parseWorkerTable(text: []const u8, allocator: std.mem.Allocator) ![]ShardRow {
    var rows = std.ArrayList(ShardRow).empty;
    errdefer rows.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        var col = std.mem.tokenizeScalar(u8, line, ' ');
        const c0 = col.next() orelse continue;
        const worker = std.fmt.parseInt(u64, c0, 10) catch continue; // 表头/说明行
        const queue = std.fmt.parseInt(u64, col.next() orelse "", 10) catch continue;
        const load = std.fmt.parseInt(u64, col.next() orelse "", 10) catch continue;
        const rx = std.fmt.parseInt(u64, col.next() orelse "", 10) catch continue;
        const tx = std.fmt.parseInt(u64, col.next() orelse "", 10) catch continue;
        try rows.append(allocator, .{
            .worker = worker,
            .queue = queue,
            .load = load,
            .rx_frames = rx,
            .tx_frames = tx,
        });
    }
    return rows.toOwnedSlice(allocator);
}

/// 纯函数均衡度分析（阈值判定集中在此，便于单测覆盖生产逻辑）。
pub fn analyzeLoad(rows: []const ShardRow) LoadSkew {
    var s: LoadSkew = .{};
    if (rows.len == 0) return s;
    s.shards = rows.len;
    var min_load: u64 = std.math.maxInt(u64);
    for (rows) |r| {
        s.total_load += r.load;
        if (r.load > s.max_load) s.max_load = r.load;
        if (r.load < min_load) min_load = r.load;
    }
    s.min_load = min_load;
    s.mean_load = @as(f64, @floatFromInt(s.total_load)) / @as(f64, @floatFromInt(rows.len));
    if (s.mean_load > 0) s.skew_pct = (@as(f64, @floatFromInt(s.max_load)) - s.mean_load) / s.mean_load * 100.0;
    s.imbalanced = rows.len > 1 and s.mean_load > 0 and @as(f64, @floatFromInt(s.max_load)) > s.mean_load * 2.0;
    s.idle_shard = rows.len > 1 and s.total_load > 0 and s.min_load == 0;
    return s;
}

pub fn renderWorkers(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    const resp_opt = queryUds(allocator, sock_path, "show workers");
    const resp = resp_opt orelse "";
    defer if (resp_opt) |s| allocator.free(s);

    const rows = try parseWorkerTable(resp, allocator);
    defer allocator.free(rows);
    const skew = analyzeLoad(rows);

    if (is_json) {
        if (resp_opt == null) {
            printJsonUnreachable("workers", sock_path);
            return;
        }
        const data = try buildWorkersJson(allocator, rows, skew);
        defer allocator.free(data);
        printJsonEnvelope("workers", data);
        return;
    }

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[Worker/Shard 分流均衡透视] Shard Load Balance{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (resp_opt == null) {
        warnDaemonUnreachable("show workers", sock_path);
        return;
    }
    if (!skew.valid()) {
        // daemon 可达但没有可解析的 shard 行：运行时未初始化或输出格式已漂移
        out.print("  {s}[?] daemon 未返回可解析的 shard 行（runtime 未初始化，或 `show workers` 列格式已变更）{s}\n\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
        return;
    }

    var bar_buf: [128]u8 = undefined;
    out.print("{s}  SHARD  QUEUE      LOAD       RX_FRAMES    TX_FRAMES   负载占比{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    for (rows) |r| {
        const pct: f64 = if (skew.max_load > 0)
            @as(f64, @floatFromInt(r.load)) * 100.0 / @as(f64, @floatFromInt(skew.max_load))
        else
            0;
        out.print("  {d:<6} {d:<7} {d:<9} {d:<11} {d:<11} {s}\n", .{
            r.worker,                                               r.queue, r.load, r.rx_frames, r.tx_frames,
            format.renderBar(&bar_buf, pct, format.BAR_WIDTH_WIDE),
        });
    }

    out.print("\n  shard 数: {d}   总负载: {d}   最热: {d}   最冷: {d}   均值: {d:.1}\n", .{
        skew.shards, skew.total_load, skew.max_load, skew.min_load, skew.mean_load,
    });
    out.print("  偏斜度: {s}{d:.1}%{s} (最热 shard 相对均值)\n", .{
        if (skew.imbalanced) format.ansi(.yellow) else format.ansi(.green), skew.skew_pct, format.ansi(.reset),
    });

    if (skew.imbalanced) {
        out.print("  {s}[!] 分流偏斜：最热 shard 负载超过均值 2 倍。复核 RSS 队列数/网卡多队列启用与 Toeplitz key；\n", .{
            format.ansi(.yellow),
        });
        out.print("      单流压测场景建议按 IP→端口固定映射发压（同流必须落同一 RX queue，不得改时间轮询）。{s}\n", .{
            format.ansi(.reset),
        });
    }
    if (skew.idle_shard) {
        out.print("  {s}[!] 存在空转 shard（load=0）：该队列未收到 steering 流量，检查 XDP redirect map 与 queue 绑定{s}\n", .{
            format.ansi(.yellow), format.ansi(.reset),
        });
    }
    if (!skew.imbalanced and !skew.idle_shard) {
        out.print("  {s}[✓] 分流均衡：无明显偏斜与空转队列{s}\n\n", .{ format.ansi(.green), format.ansi(.reset) });
    } else {
        out.print("\n", .{});
    }
}

/// JSON 结构化：daemon 无 workers-json，键名由本视图固定下发（消费方只依赖这些键）。
fn buildWorkersJson(allocator: std.mem.Allocator, rows: []const ShardRow, skew: LoadSkew) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"shards\":[");
    for (rows, 0..) |r, idx| {
        if (idx != 0) try buf.append(allocator, ',');
        try buf.print(allocator, "{{\"worker\":{d},\"queue\":{d},\"load\":{d},\"rx_frames\":{d},\"tx_frames\":{d}}}", .{
            r.worker, r.queue, r.load, r.rx_frames, r.tx_frames,
        });
    }
    try buf.print(allocator, "],\"shard_count\":{d},\"total_load\":{d},\"max_load\":{d},\"min_load\":{d}," ++
        "\"mean_load\":{d:.1},\"skew_pct\":{d:.1},\"imbalanced\":{s},\"idle_shard\":{s}}}", .{
        skew.shards,    skew.total_load, skew.max_load,                            skew.min_load,
        skew.mean_load, skew.skew_pct,   if (skew.imbalanced) "true" else "false", if (skew.idle_shard) "true" else "false",
    });
    return buf.toOwnedSlice(allocator);
}

test "workers: parseWorkerTable 跳过表头与残缺行" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const text =
        \\SHARD    QUEUE    LOAD       RX_PKTS    TX_PKTS
        \\0        0        120        4000       3800
        \\1        1        80         2600       2500
        \\broken row with too few columns
        \\2 2 x y z
    ;
    const rows = try parseWorkerTable(text, allocator);
    defer allocator.free(rows);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(u64, 120), rows[0].load);
    try testing.expectEqual(@as(u64, 2500), rows[1].tx_frames);
}

test "workers: analyzeLoad 判定偏斜与空转" {
    const testing = std.testing;

    // 空输入不得除零
    const empty = analyzeLoad(&.{});
    try testing.expectEqual(false, empty.valid());
    try testing.expectEqual(@as(f64, 0), empty.skew_pct);

    const balanced = analyzeLoad(&[_]ShardRow{
        .{ .load = 100 }, .{ .load = 100 }, .{ .load = 100 }, .{ .load = 100 },
    });
    try testing.expectEqual(@as(u64, 400), balanced.total_load);
    try testing.expectEqual(@as(f64, 100), balanced.mean_load);
    try testing.expectEqual(@as(f64, 0), balanced.skew_pct);
    try testing.expectEqual(false, balanced.imbalanced);
    try testing.expectEqual(false, balanced.idle_shard);

    // 最热 > 均值 2 倍 → 偏斜；同时存在 load=0 的队列 → 空转
    const skewed = analyzeLoad(&[_]ShardRow{
        .{ .load = 900 }, .{ .load = 100 }, .{ .load = 0 }, .{ .load = 0 },
    });
    try testing.expectEqual(@as(u64, 900), skewed.max_load);
    try testing.expectEqual(@as(u64, 0), skewed.min_load);
    try testing.expectEqual(true, skewed.imbalanced);
    try testing.expectEqual(true, skewed.idle_shard);

    // 单 shard 不构成偏斜（没有可比较的第二个队列）
    const single = analyzeLoad(&[_]ShardRow{.{ .load = 500 }});
    try testing.expectEqual(false, single.imbalanced);
}

test "workers: JSON 结构可被 std.json 解析且键名固定" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const rows = &[_]ShardRow{.{ .worker = 0, .queue = 0, .load = 120, .rx_frames = 4000, .tx_frames = 3800 }};
    const skew = analyzeLoad(rows);
    const data = try buildWorkersJson(allocator, rows, skew);
    defer allocator.free(data);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, data, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqual(@as(usize, 1), obj.get("shards").?.array.items.len);
    try testing.expectEqual(@as(i64, 120), obj.get("shards").?.array.items[0].object.get("load").?.integer);
    try testing.expect(obj.get("skew_pct") != null);
    try testing.expect(obj.get("imbalanced") != null);
    try testing.expect(obj.get("idle_shard") != null);
}

/// daemon `show workers` 文本表样本（首行为表头，必须被丢弃）。
/// 特意造出“最热 shard > 2×均值”与“load=0 空转队列”，让两条告警分支都进入 golden。
const WORKERS_FIXTURE =
    \\SHARD QUEUE      LOAD       RX_FRAMES    TX_FRAMES
    \\0 0       90000     120000      118000
    \\1 1       30000     40000       39000
    \\2 2       0         0           0
    \\3 3       45000     60000       58000
;

test "workers: 渲染契约 golden（完整数据通路：UDS 回放→表格解析→文本）" {
    const testing = std.testing;
    const uds = @import("../tests/uds_server.zig");
    const golden = @import("../tests/golden.zig");

    var sbuf: [96]u8 = undefined;
    const sock = try uds.testSockPath(&sbuf, "workers-golden");
    const replies = [_]uds.Reply{.{ .cmd = "show workers", .resp = WORKERS_FIXTURE }};
    const t = try std.Thread.spawn(.{}, uds.serve, .{ sock, &replies, @as(usize, 1) });
    defer t.join();

    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&ts, null);

    format.configureColor(.never, false);
    const allocator = std.heap.page_allocator;
    try out.beginCapture(allocator);
    try renderWorkers(allocator, sock, false);
    const got = out.endCapture() orelse return testing.expect(false);
    defer allocator.free(got);

    // 表格行与条宽度由行内空格锁定；结尾空行不参与比对（见 tests/golden.zig）
    try golden.compare(got, WORKERS_GOLDEN, true);
}

/// 渲染契约 golden：取自 WORKERS_FIXTURE 经完整通路的真实输出（含两条告警分支）。
const WORKERS_GOLDEN =
    \\
    \\================================================================================
    \\  [Worker/Shard 分流均衡透视] Shard Load Balance
    \\================================================================================
    \\
    \\  SHARD  QUEUE      LOAD       RX_FRAMES    TX_FRAMES   负载占比
    \\  0      0       90000     120000      118000      [████████████████████] 100.0%
    \\  1      1       30000     40000       39000       [██████░░░░░░░░░░░░░░]  33.3%
    \\  2      2       0         0           0           [░░░░░░░░░░░░░░░░░░░░]   0.0%
    \\  3      3       45000     60000       58000       [██████████░░░░░░░░░░]  50.0%
    \\
    \\  shard 数: 4   总负载: 165000   最热: 90000   最冷: 0   均值: 41250.0
    \\  偏斜度: 118.2% (最热 shard 相对均值)
    \\  [!] 分流偏斜：最热 shard 负载超过均值 2 倍。复核 RSS 队列数/网卡多队列启用与 Toeplitz key；
    \\      单流压测场景建议按 IP→端口固定映射发压（同流必须落同一 RX queue，不得改时间轮询）。
    \\  [!] 存在空转 shard（load=0）：该队列未收到 steering 流量，检查 XDP redirect map 与 queue 绑定
;
