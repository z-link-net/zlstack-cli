//! `--verify-shm` 对账：UDS 快照与 SHM stats.bin 比对。
const std = @import("std");
const os_paths = @import("os_paths.zig");
const out = @import("output.zig");
const views = @import("views.zig");
const format = @import("format.zig");
const shm_stats = @import("shm_stats.zig");
const exit_codes = @import("exit_codes.zig");
const EXIT_DAEMON_UNREACHABLE = exit_codes.EXIT_DAEMON_UNREACHABLE;
const EXIT_DEGRADED = exit_codes.EXIT_DEGRADED;

/// SHM 探测结果：命中的文件 + 按 shm_stats 解析出的快照。
pub const ShmProbe = struct {
    found: bool = false,
    path: []const u8 = "",
    snap: shm_stats.Snapshot = .{},

    /// 「找到文件」不等于「能读懂」：布局不认识时必须 SKIP，不能把 unknown 当 0 计数。
    fn readable(self: ShmProbe) bool {
        return self.snap.isReadable();
    }
};

fn probeShmStats(allocator: std.mem.Allocator) ShmProbe {
    const candidates = [_][]const u8{
        os_paths.stats_bin_fallback,
        os_paths.shm_stats,
    };
    for (candidates) |candidate| {
        const bytes = views.readFileAlloc(allocator, candidate, 4096) orelse continue;
        defer allocator.free(bytes);
        return .{ .found = true, .path = candidate, .snap = shm_stats.parse(bytes) };
    }
    return .{};
}

/// 取 UDS `show stats` 的对账字段；任一缺失即整段不可对账。
/// 旧实现走 parseKvInt（缺失=0）：daemon 少吐一个字段会凭空造出 100% 漂移，
/// 把「契约字段缺失」误报成「口径不一致」。
fn countersFromUds(text: []const u8) ?shm_stats.Counters {
    const rx = format.parseKvIntOpt(text, "rx_packets") orelse return null;
    const tx = format.parseKvIntOpt(text, "tx_packets") orelse return null;
    const rx_bytes = format.parseKvIntOpt(text, "rx_bytes") orelse return null;
    const tx_bytes = format.parseKvIntOpt(text, "tx_bytes") orelse return null;
    const errors = format.parseKvIntOpt(text, "errors") orelse return null;
    return .{
        .rx_packets = rx,
        .tx_packets = tx,
        .rx_bytes = rx_bytes,
        .tx_bytes = tx_bytes,
        .errors = errors,
    };
}

fn countersFromShm(snap: shm_stats.Snapshot) shm_stats.Counters {
    return .{
        .rx_packets = snap.rx_packets,
        .tx_packets = snap.tx_packets,
        .rx_bytes = snap.rx_bytes,
        .tx_bytes = snap.tx_bytes,
        .errors = snap.errors,
    };
}

/// 对账结论。除 pass/drift 外都是「没拿到可采信的结论」，一律走 SKIP + 非零退出码，
/// 由 status 文本告诉运维到底是哪一环缺了。
pub const VerifyStatus = enum {
    pass,
    drift,
    inconclusive_sampling_moved,
    skipped_shm_missing,
    skipped_format_unknown,
    skipped_uds_fields_missing,

    pub fn label(self: VerifyStatus) []const u8 {
        return @tagName(self);
    }
};

/// 裁决顺序即诊断优先级：先问「有没有数据源」，再问「读不读得懂」，
/// 最后才比数值——反过来会把「SHM 没起」误报成「计数器漂移」。
pub fn decideVerifyStatus(
    uds: ?shm_stats.Counters,
    probe: ShmProbe,
    sample_stable: bool,
    verdicts: []const shm_stats.FieldVerdict,
) VerifyStatus {
    if (!probe.found) return .skipped_shm_missing;
    if (!probe.readable()) return .skipped_format_unknown;
    if (uds == null) return .skipped_uds_fields_missing;
    if (!sample_stable) return .inconclusive_sampling_moved;
    return if (shm_stats.allWithin(verdicts)) .pass else .drift;
}

fn appendCountersJson(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), c: shm_stats.Counters) !void {
    try buf.print(allocator, "{{\"rx_packets\":{d},\"tx_packets\":{d},\"rx_bytes\":{d},\"tx_bytes\":{d},\"errors\":{d}}}", .{
        c.rx_packets,
        c.tx_packets,
        c.rx_bytes,
        c.tx_bytes,
        c.errors,
    });
}

fn renderVerifyJson(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    status: VerifyStatus,
    tolerance_pct: f64,
    verdicts: []const shm_stats.FieldVerdict,
    uds: ?shm_stats.Counters,
    probe: ShmProbe,
    sample_stable: bool,
) !void {
    try buf.print(allocator,
        \\{{"verify_shm":true,"status":"{s}","verified":{},"drift_tolerance_pct":{d:.2},"max_drift_pct":{d:.2},"sample_stable":{},"shm_found":{},"shm_format":"{s}","shm_path":"{s}","uds":
    , .{
        status.label(),
        status == .pass,
        tolerance_pct,
        shm_stats.maxDrift(verdicts),
        sample_stable,
        probe.found,
        probe.snap.format.label(),
        probe.path,
    });
    if (uds) |c| {
        try appendCountersJson(allocator, buf, c);
    } else {
        try buf.appendSlice(allocator, "null");
    }
    try buf.appendSlice(allocator, ",\"shm\":");
    if (probe.readable()) {
        try appendCountersJson(allocator, buf, countersFromShm(probe.snap));
    } else {
        try buf.appendSlice(allocator, "null");
    }
    try buf.appendSlice(allocator, ",\"fields\":[");
    for (verdicts, 0..) |v, i| {
        if (i > 0) try buf.appendSlice(allocator, ",");
        try buf.print(allocator, "{{\"name\":\"{s}\",\"uds\":{d},\"shm\":{d},\"drift_pct\":{d:.2},\"within_tolerance\":{s}}}", .{
            v.name,
            v.uds,
            v.shm,
            v.drift_pct,
            if (v.within_tolerance) "true" else "false",
        });
    }
    try buf.print(allocator, "],\"first_exceeding\":", .{});
    if (shm_stats.firstExceeding(verdicts)) |name| {
        try buf.print(allocator, "\"{s}\"", .{name});
    } else {
        try buf.appendSlice(allocator, "null");
    }
    try buf.appendSlice(allocator, "}");
}

pub fn executeVerifyShm(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool, tolerance_pct: f64) !void {
    const before = views.queryUds(allocator, sock_path, "show stats") orelse {
        if (is_json) {
            views.printJsonUnreachable("stats", sock_path);
        } else {
            views.warnDaemonUnreachable("stats(uds)", sock_path);
        }
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    };
    defer allocator.free(before);

    const uds = countersFromUds(before);
    const probe = probeShmStats(allocator);
    const after = views.queryUds(allocator, sock_path, "show stats");
    const sample_stable = if (after) |a| std.mem.eql(u8, before, a) else false;
    if (after) |a| allocator.free(a);

    // 逐字段对账：5 个计数器各自独立判定。旧实现只比 rx_packets，tx/errors 完全不参与
    // 裁决——漂移恰好落在被忽略的字段时照样输出 PASS，错误结论被送进监控门禁。
    var verdict_buf: [shm_stats.FIELD_COUNT]shm_stats.FieldVerdict = undefined;
    var verdicts: []shm_stats.FieldVerdict = verdict_buf[0..0];
    if (uds) |u| {
        if (probe.readable()) {
            const n = shm_stats.reconcile(u, countersFromShm(probe.snap), tolerance_pct, &verdict_buf);
            verdicts = verdict_buf[0..n];
        }
    }
    const status = decideVerifyStatus(uds, probe, sample_stable, verdicts);
    const passed = status == .pass;

    if (is_json) {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);
        renderVerifyJson(allocator, &buf, status, tolerance_pct, verdicts, uds, probe, sample_stable) catch {
            views.printJsonEnvelope("stats", "{\"verify_shm\":true,\"status\":\"json_alloc_failed\"}");
            std.process.exit(EXIT_DEGRADED);
        };
        views.printJsonEnvelope("stats", buf.items);
    } else {
        out.print("================================================================================\n", .{});
        out.print("  [口径交叉对账哨兵] UDS 瞬时快照 与 SHM 共享内存统计校验 (--verify-shm)\n", .{});
        out.print("================================================================================\n\n", .{});

        if (uds) |c| {
            out.print("  • UDS 瞬时指标:  rx={d:<10} tx={d:<10} rx_bytes={d:<10} tx_bytes={d:<10} errors={d}\n", .{ c.rx_packets, c.tx_packets, c.rx_bytes, c.tx_bytes, c.errors });
        } else {
            out.print("  • UDS 瞬时指标:  {s}契约字段缺失（rx/tx/rx_bytes/tx_bytes/errors 至少一项未给出）{s}\n", .{ format.ansi(.yellow), format.ansi(.reset) });
        }
        if (probe.found) {
            if (probe.readable()) {
                const c = countersFromShm(probe.snap);
                out.print("  • SHM 统计快照:  rx={d:<10} tx={d:<10} rx_bytes={d:<10} tx_bytes={d:<10} errors={d}\n", .{ c.rx_packets, c.tx_packets, c.rx_bytes, c.tx_bytes, c.errors });
                out.print("  • SHM 文件:      {s}（格式: {s}，version={d}，读取 {d} 字节）\n", .{ probe.path, probe.snap.format.label(), probe.snap.version, probe.snap.byte_len });
            } else {
                out.print("  • SHM 文件:      {s} 存在但布局不可识别（magic/version 不匹配），按 SKIP 处理而非当作 0 计数\n", .{probe.path});
            }
        } else {
            out.print("  • SHM 统计快照:  不可用（未找到 stats.bin，已降级为 SKIP 而非伪造 PASS）\n", .{});
        }
        out.print("  • 采样一致性:    {s}\n", .{if (sample_stable) "稳定（两次 UDS 快照相同，可比口径）" else "采样在读取期间发生漂移，结论不可采信"});
        out.print("  • 每字段容差:    {d:.2}%（--drift-tolerance 可覆盖）\n\n", .{tolerance_pct});

        if (verdicts.len > 0) {
            out.print("  {s}字段级对账（任一字段超差即整体不通过）{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
            out.print("  {s:<12}{s:>16}{s:>16}{s:>10}   结论\n", .{ "字段", "UDS", "SHM", "偏差" });
            for (verdicts) |v| {
                const c = if (v.within_tolerance) format.ansi(.green) else format.ansi(.red);
                out.print("  {s:<12}{d:>16}{d:>16}{d:>9.2}%   {s}{s}{s}\n", .{
                    v.name,              v.uds, v.shm, v.drift_pct,
                    c,
                    if (v.within_tolerance) "OK" else "超差",
                    format.ansi(.reset),
                });
            }
            out.print("\n", .{});
        }

        if (passed) {
            out.print("  {s}{s}[✓ PASS]{s} 5 项计数器偏差均 ≤ {d:.2}%\n\n", .{ format.ansi(.green), format.ansi(.bold), format.ansi(.reset), tolerance_pct });
        } else if (status == .drift) {
            const bad = shm_stats.firstExceeding(verdicts) orelse "unknown";
            out.print("  {s}{s}[⚠ WARN]{s} 字段 {s} 偏差 > {d:.2}%，请排查采样时钟差或字段定义\n\n", .{ format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset), bad, tolerance_pct });
        } else {
            out.print("  {s}{s}[− SKIP]{s} {s}（退出码 {d}）\n\n", .{ format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset), status.label(), EXIT_DEGRADED });
        }
    }

    if (!passed) std.process.exit(EXIT_DEGRADED);
}
