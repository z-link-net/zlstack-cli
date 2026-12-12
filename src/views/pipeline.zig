//! Pipeline 流水线视图：数据面各阶段计数与丢包。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const jsonSection = common.jsonSection;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;
const renderSpscQueueSummary = common.renderSpscQueueSummary;

// ============================================================================
// 4. SPSC 共享内存流水线与多核分流 (pipeline)
// ============================================================================
pub fn renderPipeline(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    if (is_json) {
        const pipe_opt = queryUds(allocator, sock_path, "show pipeline-json");
        defer if (pipe_opt) |s| allocator.free(s);
        if (pipe_opt != null) {
            // 直通也要过 jsonSection：daemon 不认 `-json` 变体时回的是文本，原样塞进信封会得到非法 JSON。
            printJsonEnvelope("pipeline", jsonSection(pipe_opt));
            return;
        }
        // fail-closed：不可达时输出显式错误状态，而非伪零值
        printJsonUnreachable("pipeline", sock_path);
        return;
    }
    const pipe_opt = queryUds(allocator, sock_path, "show pipeline");
    defer if (pipe_opt) |s| allocator.free(s);

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[SPSC 共享内存流水线与 RSS 多队列分流] Lock-free SPSC Shard Telemetry{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (pipe_opt == null) {
        warnDaemonUnreachable("pipeline 遥测 (show pipeline)", sock_path);
    }

    out.print("【1. SPSC 16 通道共享内存队列调度统计】\n", .{});
    // 源不可达时打 n/a：旧写法把 null 当空串再 parseKvInt → 三个读数全成 0，
    // 与「真的没有流量」同形（stderr 告警进不了 --output 报告）。
    var na: [4][32]u8 = undefined; // 每行各自独占一格缓冲（同一 print 内复用会被求值顺序覆写）
    out.print("  • 业务推进条目 (execution_typed):  {s}\n", .{common.numOrNa(&na[0], pipe_opt, "execution_typed")});
    out.print("  • 调度轮数 (Schedule Rounds):   {s}\n", .{common.numOrNa(&na[1], pipe_opt, "app_runtime_worker_rounds")});
    out.print("  • 驱动推进执行 (Worker Drives): {s}\n", .{common.numOrNa(&na[2], pipe_opt, "app_runtime_worker_drive")});
    const owner_mismatch: ?u64 = if (pipe_opt) |s| format.parseKvIntOpt(s, "execution_protocol_owner_mismatch") else null;
    if (pipe_opt != null and owner_mismatch != null) {
        const om = owner_mismatch.?;
        out.print("  • 协议所有权匹配 (Queue Match): {s}{s}{s} ({d} mismatch)\n\n", .{
            if (om == 0) format.ansi(.green) else format.ansi(.yellow),
            if (om == 0) "OK" else "MISMATCH",
            format.ansi(.reset),
            om,
        });
    } else if (pipe_opt == null) {
        out.print("  • 协议所有权匹配 (Queue Match): {s}[?] 数据源不可达{s}\n\n", .{ format.ansi(.dim), format.ansi(.reset) });
    } else {
        out.print("  • 协议所有权匹配 (Queue Match): {s}[?] daemon 未下发该计数器{s}\n\n", .{ format.ansi(.dim), format.ansi(.reset) });
    }

    out.print("【2. 物理队列与 Worker 亲和性多核负载分流】\n", .{});
    _ = renderSpscQueueSummary(allocator, sock_path);

    out.print("\n{s}【3. 端到端协议栈流转计数器链 (Pipeline Step Flow)】{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (pipe_opt == null) {
        // 与第 1 节 Queue Match 同口径：数据源不可达时不得打印一条全零流转链——
        // 全零会被读成「物理收包 0 = 没有流量」，掩盖 daemon 已死这一真实原因。
        out.print("  {s}[?] 数据源不可达（show pipeline），流转计数不可用{s}\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
        return;
    }
    out.print("  [物理接收]  rx_packets:       {s}\n", .{common.numOrNa(&na[0], pipe_opt, "rx_packets")});
    out.print("     ↓\n", .{});
    out.print("  [握手建立]  conn_established: {s} (ctrl_accept_processed: {s})\n", .{
        common.numOrNa(&na[1], pipe_opt, "conn_established"), common.numOrNa(&na[2], pipe_opt, "ctrl_accept_processed"),
    });
    out.print("     ↓\n", .{});
    out.print("  [业务推进]  execution_typed:  {s} (delivery_batch_items: {s})\n", .{
        common.numOrNa(&na[3], pipe_opt, "execution_typed"), common.numOrNa(&na[0], pipe_opt, "delivery_batch_items"),
    });
    out.print("     ↓\n", .{});
    out.print("  [发送排队]  tx_enqueue:       {s} (tx_alloc: {s})\n", .{
        common.numOrNa(&na[1], pipe_opt, "tx_enqueue"), common.numOrNa(&na[2], pipe_opt, "tx_alloc"),
    });
    out.print("     ↓\n", .{});
    out.print("  [硬件发送]  tx_submit:        {s}\n", .{common.numOrNa(&na[3], pipe_opt, "tx_submit")});
    out.print("     ↓\n", .{});
    out.print("  [完成回收]  cq_completion:    {s} (tx_free: {s})\n", .{
        common.numOrNa(&na[0], pipe_opt, "cq_completion"), common.numOrNa(&na[1], pipe_opt, "tx_free"),
    });
}

test "pipeline: parse pipeline flow metrics" {
    const testing = std.testing;
    const sample = "rx_packets=1000\nconn_established=500\nexecution_typed=900\n";
    try testing.expectEqual(@as(u64, 1000), format.parseKvInt(sample, "rx_packets"));
    try testing.expectEqual(@as(u64, 500), format.parseKvInt(sample, "conn_established"));
    try testing.expectEqual(@as(u64, 900), format.parseKvInt(sample, "execution_typed"));
}
