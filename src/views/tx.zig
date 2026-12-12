//! TX 发送引擎视图：发送队列、UMEM 借出、冲刷统计。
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

// ============================================================================
// 5. TX 发送引擎与零拷贝模式 (tx)
// ============================================================================
pub fn renderTx(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    if (is_json) {
        const tx_opt_json = queryUds(allocator, sock_path, "show tx-json");
        defer if (tx_opt_json) |s| allocator.free(s);
        if (tx_opt_json != null) {
            // 直通也要过 jsonSection：daemon 不认 `-json` 变体时回的是文本，原样塞进信封会得到非法 JSON。
            printJsonEnvelope("tx", jsonSection(tx_opt_json));
            return;
        }
        // fail-closed：不可达时输出显式错误状态
        printJsonUnreachable("tx", sock_path);
        return;
    }
    const tx_opt = queryUds(allocator, sock_path, "show tx");
    const tx_str = tx_opt orelse "";
    defer if (tx_opt) |s| allocator.free(s);

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[TX 发送引擎与零拷贝内存分析] TX Zero-Copy & SHM Buffer Telemetry{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (tx_opt == null) {
        warnDaemonUnreachable("tx 遥测 (show tx)", sock_path);
    }
    // 声明进 stdout：否则 `--output` 留下的报告里，下面每一列 0 都与实测同形。
    common.printSourcesDegradeNote(&.{"show tx"}, &.{tx_opt != null});

    // 每列单独一块缓冲：同一条 print 里复用会被实参求值顺序覆写。
    var na: [12][32]u8 = undefined;
    out.print("【1. 发送架构模式】\n", .{});
    const tx_mode = format.parseKvString(tx_str, "app_tx_mode");
    out.print("  → 发送引擎模式:       {s}{s}{s}\n", .{
        if (tx_mode == null) format.ansi(.dim) else format.ansi(.green),
        tx_mode orelse "?(daemon 未下发 app_tx_mode)",
        format.ansi(.reset),
    });
    out.print("  → 发送数据包累计:     {s} 帧 ({s})\n\n", .{
        common.countOrNa(&na[0], tx_opt, "tx_packets"),
        common.bytesOrNa(&na[1], tx_opt, "tx_bytes"),
    });
    // B5 链路证实：UDP TX dispatch 入口计数（与 pipeline tx_submit 结局成对）。
    var udp_na: [32]u8 = undefined;
    out.print("  → UDP TX dispatch 入口: {s} 次 (B5 QUIC→AF_XDP 链路证实)\n\n", .{
        common.numOrNa(&udp_na, tx_opt, "tx_udp_dispatched"),
    });

    out.print("【2. 内存复制与零拷贝消除】\n", .{});
    out.print("  → 传统复制调用次数:   {s} 次\n", .{common.numOrNa(&na[2], tx_opt, "copy_calls")});
    out.print("  → 传统复制字节数:     {s} 字节\n", .{common.numOrNa(&na[3], tx_opt, "copy_bytes")});
    out.print("  → 报文长度区间分布:   <=64B: {s} | 65-128B: {s} | 129-512B: {s} | >512B: {s}\n\n", .{
        common.numOrNa(&na[4], tx_opt, "copy_len_le_64"),
        common.numOrNa(&na[5], tx_opt, "copy_len_65_128"),
        common.numOrNa(&na[6], tx_opt, "copy_len_129_512"),
        common.numOrNa(&na[7], tx_opt, "copy_len_gt_512"),
    });

    out.print("【3. SHM 共享内存投递队列与冲刷批大小】\n", .{});
    out.print("  • 投递队列平均深度:   {s}\n", .{common.numOrNa(&na[8], tx_opt, "delivery_queue_depth_avg")});
    out.print("  • 投递队列峰值深度:   {s}\n", .{common.numOrNa(&na[9], tx_opt, "delivery_queue_depth_max")});
    out.print("  • 批量冲刷条目数:     {s}\n", .{common.numOrNa(&na[10], tx_opt, "flush_items")});
    out.print("  • 平均冲刷批大小:     {s} 条目/批\n", .{common.numOrNa(&na[11], tx_opt, "flush_avg_batch")});

    // Phase 8 / Task 12.4: UMEM lend 水位仲裁观测。
    // 数据源仅为 daemon `show tx`；键缺失即「未启用/旧版本」，不得渲染成 copy 模式 + 0% 命中的伪健康值。
    // 解析与 cc-stats 共用 common.LendTelemetry，避免两个视图对同一契约各自理解。
    out.print("\n【4. UMEM Lend 水位仲裁（零拷贝/拷贝自适应）】\n", .{});
    const lend = common.parseLendTelemetry(tx_str);
    if (!lend.available) {
        out.print("  {s}→ daemon 未下发 lend 遥测（借出池未启用或 daemon 版本较旧），本节数值不可用{s}\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
        return;
    }
    const mode_color: []const u8 = if (lend.mode == 1) format.ansi(.green) else format.ansi(.yellow);
    out.print("  • 当前发送模式:       {s}{s}{s}   仲裁器: {s}{s}{s}\n", .{
        mode_color,                                                  common.lendModeLabel(lend.mode),           format.ansi(.reset),
        if (lend.active) format.ansi(.green) else format.ansi(.dim), if (lend.active) "active" else "inactive", format.ansi(.reset),
    });
    if (lend.freeRatio()) |water_pct| {
        out.print("  • 借出池水线:         {d} / {d} 块 ({d:.1}% 空闲)\n", .{ lend.free, lend.count, water_pct });
    } else {
        out.print("  • 借出池水线:         {d} / {d} 块 (池大小未下发，不渲染百分比)\n", .{ lend.free, lend.count });
    }
    out.print("  • 迟滞阈值:           high={d} low={d} (free>=high 零拷贝, free<=low 拷贝)\n", .{ lend.high, lend.low });
    out.print("  • 水位切换次数:       {d} (迟滞有效性: 越少越稳)\n", .{lend.switches});
}

/// lend_mode 取值口径（与 zlstack-abi `shm_pool.LendTxMode` 对齐）：
/// 0 = copy（SHM 批量通道），1 = zero_copy（UMEM 直接写入），其余为旧 daemon 未发布态。
/// 实现上接到 common.lendModeLabel，单一来源。
pub const lendModeLabel = common.lendModeLabel;

test "tx: lend mode labels cover copy/zero_copy/legacy" {
    const testing = std.testing;
    try testing.expectEqualStrings("copy (SHM batch channel)", lendModeLabel(0));
    try testing.expectEqualStrings("zero_copy (UMEM direct write)", lendModeLabel(1));
    try testing.expectEqualStrings("unpublished (legacy daemon)", lendModeLabel(255));
}
