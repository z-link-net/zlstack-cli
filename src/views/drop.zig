//! 丢包分析视图：RX/TX/Event 各路径丢包计数。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const queryUdsMulti = common.queryUdsMulti;
const printJsonEnvelope = common.printJsonEnvelope;
const jsonSection = common.jsonSection;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

// ============================================================================
// 6. 全链路丢包精确归因 (drop)
// ============================================================================
pub fn renderDrop(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    if (is_json) {
        const drop_opt = queryUds(allocator, sock_path, "show drop-json");
        defer if (drop_opt) |s| allocator.free(s);
        if (drop_opt != null) {
            // 直通也要过 jsonSection：daemon 不认 `-json` 变体时回的是文本，原样塞进信封会得到非法 JSON。
            printJsonEnvelope("drop", jsonSection(drop_opt));
            return;
        }
        // fail-closed：不可达时输出显式错误状态，而非“零丢包”伪健康
        printJsonUnreachable("drop", sock_path);
        return;
    }
    // P2#12: 批量查询 — 合并 drop 和 pipeline 查询
    const cmds = [_][]const u8{ "show drop", "show pipeline" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };
    // 保留源的存在本身：归因树里两个层的读数分属不同源，降级时必须各自定性。
    const drop_opt: ?[]const u8 = if (multi) |m| m[0] else null;
    const pipe_opt: ?[]const u8 = if (multi) |m| m[1] else null;
    const drop_str: []const u8 = drop_opt orelse "";

    // P3 #19: 健康判定场景用 parseKvIntOpt 区分“值为零”与“字段缺失”
    const drop_total_opt = format.parseKvIntOpt(drop_str, "drop_total");
    const errors_opt = format.parseKvIntOpt(drop_str, "errors");
    const drop_total = drop_total_opt orelse 0;
    const errors = errors_opt orelse 0;

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[全链路丢包精确归因诊断树] Zero-Loss Attribution & Drop Diagnostics{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    // 结论行三态：「问不到」不能说成 HEALTHY，也不能说成「存在丢包」。
    // 旧实现在源不可达时走 else 分支 → 打一屏「⚠ 存在丢包」，而下面每个数都是 0。
    if (drop_opt == null) {
        // fail-closed：采集失败不得渲染为“零丢包 HEALTHY”
        warnDaemonUnreachable("drop 遥测 (show drop/show pipeline)", sock_path);
        out.print("  {s}{s}[?] 诊断结论: 无法判定 —— show drop 数据源不可达（这不是零丢包）{s}\n\n", .{
            format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset),
        });
    } else if (drop_total_opt != null and errors_opt != null and drop_total == 0 and errors == 0) {
        out.print("  {s}{s}[✓ 诊断结论: 生产环境全链路零丢包 - HEALTHY]{s}\n\n", .{ format.ansi(.green), format.ansi(.bold), format.ansi(.reset) });
    } else {
        out.print("  {s}{s}[⚠ 诊断结论: 存在丢包，正在展开精确归因树 - WARNING]{s}\n\n", .{ format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset) });
    }
    // 声明必须进 stdout：`--output report.txt` 只留 stdout，只有 stderr 告警的话，
    // 报告里一整棵全 0 归因树与实测值完全同形。
    common.printSourcesDegradeNote(&.{ "show drop", "show pipeline" }, &.{ drop_opt != null, pipe_opt != null });

    // 归因树里每个读数单独开一块缓冲：同一条 print 复用同一变量会被实参求值
    // 顺序覆写（check_render_alias.py 拦住这类残值）。
    var na: [11][24]u8 = undefined;
    out.print("  [丢包归因全景树 (Drop Attribution Tree)]\n", .{});
    out.print("  ├─ 1. 网卡硬件驱动层 (Physical / Driver Layer)\n", .{});
    out.print("  │  ├─ 驱动丢包 (rx_drop):          {s}\n", .{common.numOrNa(&na[0], drop_opt, "rx_drop")});
    out.print("  │  ├─ 发送非法 (tx_drop):          {s}\n", .{common.numOrNa(&na[1], drop_opt, "tx_drop")});
    out.print("  │  └─ 硬件错误 (errors):           {s}\n", .{common.numOrNa(&na[2], drop_opt, "errors")});
    out.print("  │\n", .{});
    out.print("  ├─ 2. 协议栈解析与校验层 (Stack Protocol / Checksum Layer)\n", .{});
    out.print("  │  ├─ 不支持协议 (unsupported):    {s}\n", .{common.numOrNa(&na[3], pipe_opt, "app_runtime_drop_unsupported_proto")});
    out.print("  │  ├─ 畸形数据帧 (invalid_frame):  {s}\n", .{common.numOrNa(&na[4], pipe_opt, "app_runtime_drop_invalid_frame")});
    out.print("  │  └─ 校验和校验失败 (checksum):   {s}\n", .{common.numOrNa(&na[5], pipe_opt, "app_runtime_drop_checksum_fail")});
    out.print("  │\n", .{});
    out.print("  ├─ 3. 队列与缓冲溢出层 (Queue Depth & Buffer Overflow Layer)\n", .{});
    out.print("  │  ├─ 事件队列溢出 (event_drop):   {s}\n", .{common.numOrNa(&na[6], drop_opt, "event_queue_drop")});
    out.print("  │  ├─ 接收环满溢出 (rx_queue_drop):{s}\n", .{common.numOrNa(&na[7], drop_opt, "rx_queue_drop")});
    out.print("  │  └─ 发送队列满 (tx_queue_full):  {s}\n", .{common.numOrNa(&na[8], pipe_opt, "app_runtime_drop_tx_queue_full")});
    out.print("  │\n", .{});
    out.print("  └─ 4. 路由与监听器匹配层 (Route & Listener Lookup Layer)\n", .{});
    out.print("     ├─ 监听器未命中 (listener_miss):{s}\n", .{common.numOrNa(&na[9], pipe_opt, "app_runtime_listener_misses")});
    out.print("     └─ UDP分发丢包 (udp_deliver):   {s}\n\n", .{common.numOrNa(&na[10], pipe_opt, "app_runtime_drop_udp_deliver")});
}

test "drop: parse drop attribution metrics" {
    const testing = std.testing;
    const sample = "drop_total=15\nrx_drop=5\ntx_drop=2\nerrors=1\nevent_queue_drop=3\nrx_queue_drop=4\n";
    try testing.expectEqual(@as(u64, 15), format.parseKvInt(sample, "drop_total"));
    try testing.expectEqual(@as(u64, 5), format.parseKvInt(sample, "rx_drop"));
    try testing.expectEqual(@as(u64, 1), format.parseKvInt(sample, "errors"));
}
