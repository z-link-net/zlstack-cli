//! 环境与连通性自检（`zlstack-cli doctor`）。
//!
//! 只做只读检查，不修改任何系统状态；输出 pass / warn / fail 三档结论：
//! FAIL 计入查询健康度（由 main 统一收口为降级退出码 3，全部失败时为 2），
//! WARN 仅提示不改退出码（如 stats.bin 缺失只影响 --verify-shm 能力）。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");
const client = @import("../client.zig");
const shm_stats = @import("../shm_stats.zig");

const queryUds = common.queryUds;
const readFileAlloc = common.readFileAlloc;
const printJsonEnvelope = common.printJsonEnvelope;
const resolveLatencyFile = @import("latency.zig").resolveLatencyFile;

const Status = enum { pass, warn, fail };

const Check = struct {
    name: []const u8,
    status: Status,
    detail: []const u8,
};

fn statusText(s: Status) []const u8 {
    return switch (s) {
        .pass => "PASS",
        .warn => "WARN",
        .fail => "FAIL",
    };
}

fn statusGlyph(s: Status) []const u8 {
    return switch (s) {
        .pass => "✓",
        .warn => "!",
        .fail => "✗",
    };
}

fn statusColor(s: Status) []const u8 {
    return switch (s) {
        .pass => format.ansi(.green),
        .warn => format.ansi(.yellow),
        .fail => format.ansi(.red),
    };
}

/// 路径可访问性定性。`access()` 只回真/假会把「不存在」与「存在但无权限」压成同一条
/// 结论，而两者处置完全不同（起 daemon vs 改属主/权限位），因此保留 errno 语义。
const PathProbe = enum {
    present,
    missing,
    denied,
    too_long,
    unknown,

    pub fn label(self: PathProbe) []const u8 {
        return switch (self) {
            .present => "存在",
            .missing => "不存在",
            .denied => "存在但无访问权限（属主/权限位）",
            .too_long => "路径过长（超过 4096 字节）",
            .unknown => "无法判定（access 返回意外错误）",
        };
    }

    pub fn exists(self: PathProbe) bool {
        return self == .present;
    }
};

/// 检查路径可访问性（只判断能否访问，不建立连接）。
fn probePath(path: []const u8) PathProbe {
    var buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return .too_long;
    const rc = std.os.linux.access(z.ptr, 0);
    const e = std.os.linux.errno(rc);
    return switch (e) {
        .SUCCESS => .present,
        .NOENT, .NOTDIR => .missing,
        .ACCES, .PERM => .denied,
        else => .unknown,
    };
}

/// stats.bin 体检结论（纯函数）。
const StatsVerdict = struct {
    status: Status,
    reason: Reason,
    version: u16,
    byte_len: usize,

    const Reason = enum { versioned, unknown_layout };
};

/// 渲染 stats.bin 体检结论。单独接 allocator：detail 文案长度不固定，
/// 旧实现的 `bufPrint([256]u8) catch path` 一超度就静默退化成「只拼印路径」，
/// 运维看到的是被吞掉的结论。
fn statsDetail(allocator: std.mem.Allocator, self: StatsVerdict, path: []const u8) []const u8 {
    return switch (self.reason) {
        .versioned => std.fmt.allocPrint(allocator, "{s} 版本头 v{d}（快照 {d} 字节，读取 {d} 字节）", .{
            path, self.version, shm_stats.SNAPSHOT_PREFIX_SIZE, self.byte_len,
        }) catch "stats.bin ok",
        .unknown_layout => if (self.version != 0)
            std.fmt.allocPrint(allocator, "{s} 快照版本 v{d} 不被本 CLI 支持（支持 v{d}）：读不懂即 FAIL，不冒充 0 计数", .{
                path, self.version, shm_stats.VERSION,
            }) catch "stats.bin version unsupported"
        else
            std.fmt.allocPrint(allocator, "{s} 长度 {d} 字节且魔数不符：布局不可识别，读不懂即 FAIL，不冒充 0 计数", .{
                path, self.byte_len,
            }) catch "stats.bin unparseable",
    };
}

/// 只依赖 shm_stats 的同一份布局定义。旧实现在此手写 `bytes[4..6]` 取 version，
/// 与 main.zig 的第二份 extern struct 一起构成「同一契约两处定义」——abi 漂移时
/// 只有一处会报错，另一处静默读出错值。
fn classifyStats(bytes: []const u8) StatsVerdict {
    const snap = shm_stats.parse(bytes);
    return switch (snap.format) {
        .versioned => .{ .status = .pass, .reason = .versioned, .version = snap.version, .byte_len = snap.byte_len },
        .unknown => .{ .status = .fail, .reason = .unknown_layout, .version = snap.version, .byte_len = snap.byte_len },
    };
}

pub fn renderDoctor(
    allocator: std.mem.Allocator,
    sock_path: []const u8,
    is_json: bool,
    latency_file: ?[]const u8,
    stats_path: []const u8,
) !void {
    // 检查项明细统一走 arena：旧实现用 `detail_bufs: [6][256]u8` + `catch path` 兜底，
    // 一旦某个 detail 超 256 字节就静默退化成「只打印路径」，运维看到的是被吞掉的结论。
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var checks = std.ArrayList(Check).empty;
    defer checks.deinit(aa);

    // 1. UDS 路径是否存在
    {
        const probe = probePath(sock_path);
        const detail = std.fmt.allocPrint(aa, "{s}：{s}", .{ sock_path, probe.label() }) catch sock_path;
        try checks.append(aa, .{ .name = "uds_path", .status = if (probe.exists()) .pass else .fail, .detail = detail });
    }

    // 2. daemon 可达性 + 3. 实例身份
    // 注意：queryUds 必须用进程级 allocator而不是 arena——它会把响应存进
    // 全局查询缓存，arena 提前释放会让后续轮次读到已失效内存。
    const info = queryUds(allocator, sock_path, "show info");
    defer if (info) |s| allocator.free(s);
    if (info) |info_str| {
        try checks.append(aa, .{
            .name = "daemon_reachable",
            .status = .pass,
            .detail = std.fmt.allocPrint(aa, "show info 返回 {d} 字节", .{info_str.len}) catch "ok",
        });
        const kernel = format.parseKvString(info_str, "Kernel") orelse "unknown";
        const pid = format.parseKvIntOpt(info_str, "Pid");
        const zc = format.parseKvString(info_str, "ZeroCopyConfigured") orelse "unknown";
        const detail = if (pid) |p|
            std.fmt.allocPrint(aa, "kernel={s} pid={d} zero_copy={s}", .{ kernel, p, zc }) catch kernel
        else
            std.fmt.allocPrint(aa, "kernel={s} pid=?(未下发) zero_copy={s}", .{ kernel, zc }) catch kernel;
        try checks.append(aa, .{ .name = "daemon_identity", .status = if (pid != null) .pass else .warn, .detail = detail });
    } else {
        try checks.append(aa, .{
            .name = "daemon_reachable",
            .status = .fail,
            .detail = std.fmt.allocPrint(aa, "show info 失败：{s}", .{client.describeErrno(client.lastErrno())}) catch "unreachable",
        });
    }

    // 4. stats.bin 格式
    {
        const path_probe = probePath(stats_path);
        if (!path_probe.exists()) {
            // 缺失只是少一项交叉校验能力（warn）；路径存在却读不出内容才需要区分权限问题
            const detail = std.fmt.allocPrint(aa, "{s}：{s}（--verify-shm 将 SKIP）", .{ stats_path, path_probe.label() }) catch stats_path;
            try checks.append(aa, .{
                .name = "stats_bin",
                .status = if (path_probe == .denied) .fail else .warn,
                .detail = detail,
            });
        } else if (readFileAlloc(allocator, stats_path, 4096)) |bytes| {
            const verdict = classifyStats(bytes);
            defer allocator.free(bytes);
            try checks.append(aa, .{ .name = "stats_bin", .status = verdict.status, .detail = statsDetail(aa, verdict, stats_path) });
        } else {
            try checks.append(aa, .{
                .name = "stats_bin",
                .status = .fail,
                .detail = std.fmt.allocPrint(aa, "{s} 存在但读取失败", .{stats_path}) catch stats_path,
            });
        }
    }

    // 5. 延迟采样文件（--latency-file / 环境变量）
    {
        const path = resolveLatencyFile(latency_file);
        const probe = probePath(path);
        const detail = if (probe.exists())
            std.fmt.allocPrint(aa, "{s} 可读", .{path}) catch path
        else
            std.fmt.allocPrint(aa, "{s}：{s}（UDS show stage-json 仍为权威数据源）", .{ path, probe.label() }) catch path;
        try checks.append(aa, .{
            .name = "latency_file",
            .status = if (probe.exists()) .pass else .warn,
            .detail = detail,
        });
    }

    // 6. 环境变量颜色策略
    {
        const no_color = std.c.getenv("NO_COLOR") != null;
        const term_dumb = if (std.c.getenv("TERM")) |t| std.mem.eql(u8, std.mem.span(t), "dumb") else false;
        try checks.append(aa, .{
            .name = "color_env",
            .status = .pass,
            .detail = std.fmt.allocPrint(aa, "NO_COLOR={s} TERM=dumb={s}", .{
                if (no_color) "set" else "unset", if (term_dumb) "yes" else "no",
            }) catch "n/a",
        });
    }

    var pass: usize = 0;
    var warn: usize = 0;
    var fail: usize = 0;
    for (checks.items) |c| switch (c.status) {
        .pass => pass += 1,
        .warn => warn += 1,
        .fail => fail += 1,
    };
    // 退出码契约：FAIL 必须可见于退出码，否则脚本无法门禁（旧实现只影响文本输出）
    common.recordDoctorFails(fail);

    if (is_json) {
        var doc = std.ArrayList(u8).empty;
        defer doc.deinit(allocator);
        try doc.appendSlice(allocator, "{\"checks\":[");
        for (checks.items, 0..) |c, idx| {
            if (idx != 0) try doc.append(allocator, ',');
            const escaped_detail = try common.jsonEscapeAlloc(allocator, c.detail);
            defer allocator.free(escaped_detail);
            const row = try std.fmt.allocPrint(allocator, "{{\"name\":\"{s}\",\"status\":\"{s}\",\"detail\":\"{s}\"}}", .{
                c.name, statusText(c.status), escaped_detail,
            });
            defer allocator.free(row);
            try doc.appendSlice(allocator, row);
        }
        const tail = try std.fmt.allocPrint(allocator, "],\"summary\":{{\"pass\":{d},\"warn\":{d},\"fail\":{d}}},\"ok\":{}}}", .{
            pass, warn, fail, fail == 0 and warn == 0,
        });
        defer allocator.free(tail);
        try doc.appendSlice(allocator, tail);
        printJsonEnvelope("doctor", doc.items);
        return;
    }

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[环境与连通性自检] zlstack-cli doctor{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    for (checks.items) |c| {
        out.print("  {s}[{s}]{s} {s:<18} {s}\n", .{
            statusColor(c.status), statusGlyph(c.status), format.ansi(.reset), c.name, c.detail,
        });
    }
    out.print("\n  结果: {s}{d} pass{s} / {s}{d} warn{s} / {s}{d} fail{s}\n", .{
        format.ansi(.green),  pass, format.ansi(.reset),
        format.ansi(.yellow), warn, format.ansi(.reset),
        format.ansi(.red),    fail, format.ansi(.reset),
    });
    if (fail > 0) {
        out.print("  {s}建议: 先确认 zlstackd 已启动（scripts/zlstack.sh list | run <name>），并用 -s 指定正确的 UDS 路径{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
        out.err("错误: doctor 自检有 {d} 项 FAIL，CLI 以降级退出码结束（daemon 不可达时为 2，部分降级为 3）\n", .{fail});
    } else if (warn > 0) {
        out.print("  {s}建议: 检查带 [!] 的项；warn 不影响主视图，但会让 --verify-shm 等交叉校验降级{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    }
    out.print("\n", .{});
}

test "doctor: probePath 区分存在、不存在与路径过长" {
    const testing = std.testing;
    try testing.expectEqual(PathProbe.present, probePath("/proc/self"));
    try testing.expectEqual(PathProbe.missing, probePath("/tmp/zlstack-cli-doctor-absent-xyz"));
    try testing.expect(probePath("/proc/self").exists());
    try testing.expect(!probePath("/tmp/zlstack-cli-doctor-absent-xyz").exists());
    // 超过 4096 的路径不会进 syscall，直接定性为 too_long（而不是误报「不存在」）
    var long_buf: [4200]u8 = undefined;
    @memset(&long_buf, 'a');
    try testing.expectEqual(PathProbe.too_long, probePath(&long_buf));
}

test "doctor: classifyStats 两态——versioned / unknown" {
    const testing = std.testing;
    var raw: [256]u8 = undefined;

    const good = try shm_stats.encode(&raw, .{ .rx_packets = 1 });
    const v_good = classifyStats(good);
    try testing.expectEqual(Status.pass, v_good.status);
    try testing.expectEqual(StatsVerdict.Reason.versioned, v_good.reason);

    // 无魔数：读不懂 → fail，不再做裸快照兼容
    var bare: [shm_stats.SNAPSHOT_PREFIX_SIZE]u8 = undefined;
    @memset(&bare, 7);
    const v_bare = classifyStats(&bare);
    try testing.expectEqual(Status.fail, v_bare.status);
    try testing.expectEqual(StatsVerdict.Reason.unknown_layout, v_bare.reason);

    // 魔数对、版本不认识：unknown 且保留 version，供 detail 说清是哪个版本漂了
    var mutated: [128]u8 = undefined;
    const m = try shm_stats.encode(&mutated, .{ .rx_packets = 1 });
    const bad_ver: u16 = 9;
    var dirty: [128]u8 = undefined;
    @memcpy(dirty[0..m.len], m);
    @memcpy(dirty[4..6], std.mem.asBytes(&bad_ver));
    const v_ver = classifyStats(&dirty);
    try testing.expectEqual(Status.fail, v_ver.status);
    try testing.expectEqual(StatsVerdict.Reason.unknown_layout, v_ver.reason);
    try testing.expectEqual(@as(u16, 9), v_ver.version);

    // 短到一个字段都读不出：FAIL（旧实现这里也是 fail，但会把 detail 吞成路径本身）
    const v_short = classifyStats("JUNK");
    try testing.expectEqual(Status.fail, v_short.status);

    const d = statsDetail(testing.allocator, v_ver, "/p/stats.bin");
    defer testing.allocator.free(d);
    try testing.expect(std.mem.indexOf(u8, d, "v9") != null);
}
