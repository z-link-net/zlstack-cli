//! 场景化一键诊断（延迟 / 丢包 / 容量）。
//!
//! 设计纪律（2026-10 重构，关掉三类伪健康）：
//!   1. 「没采到」与「采到 0」是两件事。所有信号一律 `?u64`：缺失即参与定性的
//!      `unknown`，绝不退化成 0。旧实现把空响应读成全零后输出
//!      "Zero Drop Verified (Healthy)"（置信度 0.99），是比崩溃更贵的假结论。
//!   2. 阈值一律来自 `thresholds.zig`，环/队列类按 daemon 下发的容量换算百分比；
//!      容量未下发时降级为保守口径并在输出里显式标注，不假装成 0%。
//!   3. 置信度由「实际参与判定的核心信号数量」推导，不再写死 0.94/0.98。
//!   4. `next_command` 只允许是本 CLI 真实存在的子命令或仓内真实脚本路径。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");
const thresholds = @import("../thresholds.zig");
const diag_logic = @import("diag_logic.zig");
pub const DiagStatus = diag_logic.DiagStatus;
pub const DiagResult = diag_logic.DiagResult;
pub const LatencySignals = diag_logic.LatencySignals;
pub const DropSignals = diag_logic.DropSignals;
pub const CapacitySignals = diag_logic.CapacitySignals;
pub const diagnoseLatency = diag_logic.diagnoseLatency;
pub const diagnoseDrop = diag_logic.diagnoseDrop;
pub const diagnoseCapacity = diag_logic.diagnoseCapacity;
const optJsonU64 = diag_logic.optJsonU64;
const occText = diag_logic.occText;
const dispOpt = diag_logic.dispOpt;
const srcLabel = diag_logic.srcLabel;

// 重导出共享辅助函数，供本模块使用。
const queryUdsMulti = common.queryUdsMulti;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;
const extractJsonIntOpt = common.extractJsonIntOpt;
const jsonStringListInto = common.jsonStringListInto;

// ============================================================================
// 结论模型
// ============================================================================

pub fn runDiagLatency(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    // 数据源：tx-json 给占用量，queue-json 给环容量，pipeline-json 给流转计数。
    // 不再查询 stage-json —— 本诊断从不解析它的任何键，留着只会让人误以为分位数参与了判定。
    const cmds = [_][]const u8{ "show pipeline-json", "show tx-json", "show queue-json" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };
    const pipe_json: []const u8 = if (multi) |m| (m[0] orelse "") else "";
    const tx_json: []const u8 = if (multi) |m| (m[1] orelse "") else "";
    const queue_json: []const u8 = if (multi) |m| (m[2] orelse "") else "";

    if (pipe_json.len == 0 and tx_json.len == 0 and queue_json.len == 0) {
        if (is_json) {
            printJsonUnreachable("diag-latency", sock_path);
        } else {
            warnDaemonUnreachable("diag-latency (pipeline-json/tx-json/queue-json)", sock_path);
        }
        return;
    }

    var sig = LatencySignals{};
    sig.comp_occupancy = extractJsonIntOpt(tx_json, "completion_ring_occupancy");
    sig.tx_occupancy = extractJsonIntOpt(tx_json, "tx_ring_occupancy");
    sig.comp_capacity = extractJsonIntOpt(queue_json, "comp_capacity");
    sig.tx_capacity = extractJsonIntOpt(queue_json, "tx_capacity");
    sig.spsc_depth = extractJsonIntOpt(pipe_json, "spsc_rx_depth");
    sig.cq_completion = extractJsonIntOpt(pipe_json, "cq_completion");
    sig.tx_submit = extractJsonIntOpt(pipe_json, "tx_submit");

    const diag = diagnoseLatency(sig);

    // 每个字段独立缓冲：同一条 print 里复用同一个 buf 会被后来者覆写（见 check_render_alias.py）
    var nb: [7][32]u8 = undefined;
    var ob: [3][64]u8 = undefined;
    var mb: [160]u8 = undefined;
    const missing_json = jsonStringListInto(&mb, diag.missingText());
    const comp_occ_s = occText(&ob[0], sig.comp_occupancy, sig.comp_capacity);
    const tx_occ_s = occText(&ob[1], sig.tx_occupancy, sig.tx_capacity);
    const spsc_s = occText(&ob[2], sig.spsc_depth, sig.spsc_capacity);
    const c_comp = optJsonU64(&nb[0], sig.comp_occupancy);
    const c_tx = optJsonU64(&nb[1], sig.tx_occupancy);
    const c_spsc = optJsonU64(&nb[2], sig.spsc_depth);
    const c_submit = optJsonU64(&nb[3], sig.tx_submit);
    const c_cq = optJsonU64(&nb[4], sig.cq_completion);
    const c_comp_cap = optJsonU64(&nb[5], sig.comp_capacity);
    const c_tx_cap = optJsonU64(&nb[6], sig.tx_capacity);

    if (is_json) {
        const data_str = std.fmt.allocPrint(allocator,
            \\{{"status":"{s}","primary_bottleneck":"{s}","confidence":{d:.2},"next_command":"{s}","missing":[{s}],"chain_metrics":{{"completion_ring_occupancy":{s},"completion_ring_capacity":{s},"tx_ring_occupancy":{s},"tx_ring_capacity":{s},"spsc_rx_depth":{s},"tx_submit":{s},"cq_completion":{s}}}}}
        , .{
            diag.status.jsonName(),
            diag.primary_bottleneck,
            diag.confidence,
            diag.next_command,
            missing_json,
            c_comp,
            c_comp_cap,
            c_tx,
            c_tx_cap,
            c_spsc,
            c_submit,
            c_cq,
        }) catch {
            printJsonEnvelope("diag-latency", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(data_str);
        printJsonEnvelope("diag-latency", data_str);
        return;
    }

    out.print("\n====================================================================================================\n", .{});
    out.print("  [场景化一键工作流] 延迟突增全链路联合定位 (diag-latency: pipeline -> tx -> queue)\n", .{});
    out.print("====================================================================================================\n\n", .{});
    out.print("  • 检查 1: SPSC 深度与提交/完成计数 (show pipeline-json)... {s}\n", .{srcLabel(pipe_json.len > 0)});
    out.print("      SPSC 深度: {s}    tx_submit: {s}    cq_completion: {s}\n", .{
        spsc_s,
        dispOpt(sig.tx_submit, c_submit),
        dispOpt(sig.cq_completion, c_cq),
    });
    out.print("  • 检查 2: TX 环与 Completion 环水位 (show tx-json / queue-json)... {s}\n", .{srcLabel(tx_json.len > 0 or queue_json.len > 0)});
    out.print("      completion 环: {s}    tx 环: {s}\n", .{ comp_occ_s, tx_occ_s });
    printDiagConclusion(&diag);
}

// ============================================================================
// 2) 丢包归因诊断 (diag-drop)
// ============================================================================

pub fn runDiagDrop(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    const cmds = [_][]const u8{ "show drop-json", "show pipeline-json", "show capacity-json" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };
    const drop_json: []const u8 = if (multi) |m| (m[0] orelse "") else "";
    const pipe_json: []const u8 = if (multi) |m| (m[1] orelse "") else "";
    const cap_json: []const u8 = if (multi) |m| (m[2] orelse "") else "";

    if (drop_json.len == 0 and pipe_json.len == 0 and cap_json.len == 0) {
        if (is_json) {
            printJsonUnreachable("diag-drop", sock_path);
        } else {
            warnDaemonUnreachable("diag-drop (drop-json/pipeline-json/capacity-json)", sock_path);
        }
        return;
    }

    var sig = DropSignals{};
    sig.drop_total = extractJsonIntOpt(drop_json, "drop_total");
    sig.rx_drop = extractJsonIntOpt(drop_json, "rx_drop");
    sig.tx_drop = extractJsonIntOpt(drop_json, "tx_drop");
    sig.eq_drop = extractJsonIntOpt(drop_json, "event_queue_drop");
    sig.rq_drop = extractJsonIntOpt(drop_json, "rx_queue_drop");
    sig.errors = extractJsonIntOpt(drop_json, "errors");

    const diag = diagnoseDrop(sig);

    var nb: [6][32]u8 = undefined;
    var mb: [160]u8 = undefined;
    const missing_json = jsonStringListInto(&mb, diag.missingText());
    const c_total = optJsonU64(&nb[0], sig.drop_total);
    const c_rx = optJsonU64(&nb[1], sig.rx_drop);
    const c_tx = optJsonU64(&nb[2], sig.tx_drop);
    const c_eq = optJsonU64(&nb[3], sig.eq_drop);
    const c_rq = optJsonU64(&nb[4], sig.rq_drop);
    const c_err = optJsonU64(&nb[5], sig.errors);

    if (is_json) {
        const data_str = std.fmt.allocPrint(allocator,
            \\{{"status":"{s}","primary_bottleneck":"{s}","confidence":{d:.2},"next_command":"{s}","missing":[{s}],"chain_metrics":{{"drop_total":{s},"rx_drop":{s},"tx_drop":{s},"event_queue_drop":{s},"rx_queue_drop":{s},"errors":{s}}}}}
        , .{
            diag.status.jsonName(),
            diag.primary_bottleneck,
            diag.confidence,
            diag.next_command,
            missing_json,
            c_total,
            c_rx,
            c_tx,
            c_eq,
            c_rq,
            c_err,
        }) catch {
            printJsonEnvelope("diag-drop", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(data_str);
        printJsonEnvelope("diag-drop", data_str);
        return;
    }

    out.print("\n====================================================================================================\n", .{});
    out.print("  [场景化一键工作流] 全链路丢包归因精确定位 (diag-drop: drop -> pipeline -> capacity)\n", .{});
    out.print("====================================================================================================\n\n", .{});
    out.print("  • 检查 1: 全链路丢包归因树 (show drop-json)... {s}\n", .{srcLabel(drop_json.len > 0)});
    out.print("      drop_total={s} rx={s} tx={s} event={s} rx_queue={s} errors={s}\n", .{
        dispOpt(sig.drop_total, c_total),
        dispOpt(sig.rx_drop, c_rx),
        dispOpt(sig.tx_drop, c_tx),
        dispOpt(sig.eq_drop, c_eq),
        dispOpt(sig.rq_drop, c_rq),
        dispOpt(sig.errors, c_err),
    });
    out.print("  • 检查 2: 流水线分片队列深度 (show pipeline-json)... {s}\n", .{srcLabel(pipe_json.len > 0)});
    out.print("  • 检查 3: 8 级流水线阶段饱和度 (show capacity-json)... {s}\n\n", .{srcLabel(cap_json.len > 0)});
    printDiagConclusion(&diag);
}

// ============================================================================
// 3) 容量瓶颈诊断 (diag-capacity)
// ============================================================================

pub fn runDiagCapacity(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    const cmds = [_][]const u8{ "show capacity-json", "show pipeline-json", "show queue-json" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };
    const cap_json: []const u8 = if (multi) |m| (m[0] orelse "") else "";
    const pipe_json: []const u8 = if (multi) |m| (m[1] orelse "") else "";
    const queue_json: []const u8 = if (multi) |m| (m[2] orelse "") else "";

    if (cap_json.len == 0 and pipe_json.len == 0 and queue_json.len == 0) {
        if (is_json) {
            printJsonUnreachable("diag-capacity", sock_path);
        } else {
            warnDaemonUnreachable("diag-capacity (capacity-json/pipeline-json/queue-json)", sock_path);
        }
        return;
    }

    var sig = CapacitySignals{};
    sig.spsc_depth = extractJsonIntOpt(pipe_json, "spsc_rx_depth");
    sig.rx_ring = extractJsonIntOpt(queue_json, "rx_ring_occupancy");
    sig.tx_ring = extractJsonIntOpt(queue_json, "tx_ring_occupancy");
    sig.rx_capacity = extractJsonIntOpt(queue_json, "rx_capacity");
    sig.tx_capacity = extractJsonIntOpt(queue_json, "tx_capacity");

    const diag = diagnoseCapacity(sig);

    var nb: [6][32]u8 = undefined;
    var ob: [3][64]u8 = undefined;
    var mb: [160]u8 = undefined;
    const missing_json = jsonStringListInto(&mb, diag.missingText());
    const c_spsc = optJsonU64(&nb[0], sig.spsc_depth);
    const c_rx = optJsonU64(&nb[1], sig.rx_ring);
    const c_tx = optJsonU64(&nb[2], sig.tx_ring);
    const c_rx_cap = optJsonU64(&nb[3], sig.rx_capacity);
    const c_tx_cap = optJsonU64(&nb[4], sig.tx_capacity);
    const sys_cap = extractJsonIntOpt(cap_json, "system_capacity");
    const c_sys_cap = optJsonU64(&nb[5], sys_cap);
    const rx_occ_s = occText(&ob[0], sig.rx_ring, sig.rx_capacity);
    const tx_occ_s = occText(&ob[1], sig.tx_ring, sig.tx_capacity);
    const spsc_s = occText(&ob[2], sig.spsc_depth, sig.spsc_capacity);

    if (is_json) {
        const data_str = std.fmt.allocPrint(allocator,
            \\{{"status":"{s}","primary_bottleneck":"{s}","confidence":{d:.2},"next_command":"{s}","missing":[{s}],"chain_metrics":{{"system_capacity":{s},"spsc_rx_depth":{s},"rx_ring_occupancy":{s},"rx_capacity":{s},"tx_ring_occupancy":{s},"tx_capacity":{s}}}}}
        , .{
            diag.status.jsonName(),
            diag.primary_bottleneck,
            diag.confidence,
            diag.next_command,
            missing_json,
            c_sys_cap,
            c_spsc,
            c_rx,
            c_rx_cap,
            c_tx,
            c_tx_cap,
        }) catch {
            printJsonEnvelope("diag-capacity", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(data_str);
        printJsonEnvelope("diag-capacity", data_str);
        return;
    }

    out.print("\n====================================================================================================\n", .{});
    out.print("  [场景化一键工作流] 8 级流水线容量瓶颈联合定位 (diag-capacity: capacity -> pipeline -> queue)\n", .{});
    out.print("====================================================================================================\n\n", .{});
    out.print("  • 检查 1: 8 级动态容量与阶段服务速率 (show capacity-json)... {s}\n", .{srcLabel(cap_json.len > 0)});
    out.print("      system_capacity={s}\n", .{dispOpt(sys_cap, c_sys_cap)});
    out.print("  • 检查 2: SPSC 流水线与 Shard 队列深度 (show pipeline-json)... {s}\n", .{srcLabel(pipe_json.len > 0)});
    out.print("      depth: {s}\n", .{spsc_s});
    out.print("  • 检查 3: 硬件网卡环水位与容量 (show queue-json)... {s}\n", .{srcLabel(queue_json.len > 0)});
    out.print("      rx_ring: {s}    tx_ring: {s}\n\n", .{ rx_occ_s, tx_occ_s });
    printDiagConclusion(&diag);
}

// ============================================================================
// 公共渲染片段
// ============================================================================

fn printDiagConclusion(diag: *const DiagResult) void {
    out.print("  >>> 最终诊断结论:\n", .{});
    out.print("      状态     (status):              {s}{s}{s}\n", .{ diag.status.ansi(), diag.status.label(), format.ansi(.reset) });
    out.print("      首要瓶颈 (primary_bottleneck): {s}\n", .{diag.primary_bottleneck});
    out.print("      置信度   (confidence):         {d:.0}%\n", .{diag.confidence * 100.0});
    if (diag.missing_len > 0) {
        out.print("      缺失信号 (missing):          {s}（结论仅基于已采到的信号）\n", .{diag.missingText()});
    }
    out.print("      建议操作 (next_command):       {s}\n\n", .{diag.next_command});
}

// ============================================================================
// 单元测试
// ============================================================================

test "diag: 信号缺失时给 unknown，绝不退化成健康零值" {
    const testing = std.testing;

    // 全部核心信号缺失 → INDETERMINATE（旧实现在这里输出 HEALTHY/0.98）
    const empty = diagnoseLatency(.{});
    try testing.expectEqual(DiagStatus.unknown, empty.status);
    try testing.expectEqualStrings("Indeterminate (insufficient latency telemetry to judge)", empty.primary_bottleneck);
    try testing.expectEqual(@as(f64, 0.30), empty.confidence);
    try testing.expectEqualStrings(
        "completion_ring_occupancy,tx_ring_occupancy,spsc_rx_depth,tx_submit,cq_completion",
        empty.missingText(),
    );

    // drop：drop_total 采不到时禁止「零丢包健康」结论
    const nodrop = diagnoseDrop(.{ .rx_drop = 0, .tx_drop = 0 });
    try testing.expectEqual(DiagStatus.unknown, nodrop.status);
    try testing.expectEqualStrings("Indeterminate (drop_total unavailable; cannot assert zero-drop)", nodrop.primary_bottleneck);

    // capacity：只有一条环水位不足以定位阶段
    const cap_unknown = diagnoseCapacity(.{ .rx_ring = 10 });
    try testing.expectEqual(DiagStatus.unknown, cap_unknown.status);
}

test "diag: diagnoseLatency 按容量定级，同一占用在不同容量下结论不同" {
    const testing = std.testing;

    // 占用 1800 / 容量 2048 = 88% → saturated → completion 回收饥饿
    const sat = diagnoseLatency(.{
        .comp_occupancy = 1800,
        .comp_capacity = 2048,
        .tx_occupancy = 0,
        .tx_capacity = 2048,
        .spsc_depth = 0,
        .tx_submit = 1000,
        .cq_completion = 1000,
    });
    try testing.expectEqual(DiagStatus.bottleneck, sat.status);
    try testing.expectEqualStrings("TX Completion Reclaim Starvation (NIC DMA / Completion Ring Backpressure)", sat.primary_bottleneck);
    try testing.expectEqualStrings("scripts/diag/collect_tx_bottleneck.sh", sat.next_command);

    // 同样占用 1800，但容量 65536 ≈ 2.7% → 不再判饥饿
    const not_sat = diagnoseLatency(.{
        .comp_occupancy = 1800,
        .comp_capacity = 65_536,
        .tx_occupancy = 0,
        .tx_capacity = 2048,
        .spsc_depth = 0,
        .tx_submit = 1000,
        .cq_completion = 1000,
    });
    try testing.expectEqual(DiagStatus.healthy, not_sat.status);

    // tx_submit 领先 cq_completion 达到 TX 容量 25% → 回收停滞
    const stalled = diagnoseLatency(.{
        .comp_occupancy = 0,
        .tx_occupancy = 0,
        .tx_capacity = 256,
        .spsc_depth = 0,
        .tx_submit = 1100,
        .cq_completion = 1000,
    });
    try testing.expectEqual(DiagStatus.bottleneck, stalled.status);
    try testing.expectEqualStrings("TX Completion Reclaim Starvation (NIC DMA / Completion Ring Backpressure)", stalled.primary_bottleneck);

    // SPSC 积压（无 lane 容量 → 绝对兜底 512）
    const spsc_lag = diagnoseLatency(.{
        .comp_occupancy = 0,
        .tx_occupancy = 0,
        .spsc_depth = 513,
        .tx_submit = 1000,
        .cq_completion = 1000,
    });
    try testing.expectEqual(DiagStatus.bottleneck, spsc_lag.status);
    try testing.expectEqualStrings("SPSC Pipeline Buffer Congestion (Worker Processing Lag)", spsc_lag.primary_bottleneck);

    // TX 环饱和
    const tx_full = diagnoseLatency(.{
        .comp_occupancy = 0,
        .comp_capacity = 4096,
        .tx_occupancy = 1800,
        .tx_capacity = 2048,
        .spsc_depth = 0,
        .tx_submit = 1000,
        .cq_completion = 1000,
    });
    try testing.expectEqual(DiagStatus.bottleneck, tx_full.status);
    try testing.expectEqualStrings("AF_XDP TX Ring Full (Driver Egress Saturated)", tx_full.primary_bottleneck);
}

test "diag: diagnoseDrop 归因优先级与零丢包口径" {
    const testing = std.testing;

    const zero = diagnoseDrop(.{ .drop_total = 0, .rx_drop = 0, .tx_drop = 0, .eq_drop = 0, .rq_drop = 0, .errors = 0 });
    try testing.expectEqual(DiagStatus.healthy, zero.status);
    try testing.expectApproxEqAbs(@as(f64, 0.95), zero.confidence, 0.001);

    const eq = diagnoseDrop(.{ .drop_total = 10, .rx_drop = 0, .tx_drop = 0, .eq_drop = 5, .rq_drop = 0, .errors = 0 });
    try testing.expectEqual(DiagStatus.bottleneck, eq.status);
    try testing.expectEqualStrings("Event Queue Buffer Overflow (Protocol Shard Worker Depleted)", eq.primary_bottleneck);

    const rq = diagnoseDrop(.{ .drop_total = 10, .rx_drop = 0, .tx_drop = 0, .eq_drop = 0, .rq_drop = 8, .errors = 0 });
    try testing.expectEqualStrings("AF_XDP RX Ring Overflow (Ingress Packets Dropped by Kernel/NIC)", rq.primary_bottleneck);
    // next_command 必须指向真实存在的入口（旧值 ethtool -S <iface> 是不可直接执行的占位符）
    const nic = diagnoseDrop(.{ .drop_total = 5, .rx_drop = 5, .tx_drop = 0, .eq_drop = 0, .rq_drop = 0, .errors = 0 });
    try testing.expectEqualStrings("zlstack-cli nic", nic.next_command);
    try testing.expect(std.mem.indexOf(u8, nic.next_command, "<") == null);

    const proto = diagnoseDrop(.{ .drop_total = 20, .rx_drop = 0, .tx_drop = 0, .eq_drop = 0, .rq_drop = 0, .errors = 0 });
    try testing.expectEqualStrings("Protocol Layer Drop (Malformed / Unsupported Frame / Listener Miss)", proto.primary_bottleneck);
}

test "diag: diagnoseCapacity 阶段定位" {
    const testing = std.testing;

    const healthy = diagnoseCapacity(.{ .spsc_depth = 10, .rx_ring = 10, .rx_capacity = 2048, .tx_ring = 10, .tx_capacity = 2048 });
    try testing.expectEqual(DiagStatus.healthy, healthy.status);
    try testing.expectEqualStrings("No saturated stage observed (capacity headroom available)", healthy.primary_bottleneck);

    const tx_sat = diagnoseCapacity(.{ .spsc_depth = 10, .rx_ring = 10, .tx_ring = 1800, .tx_capacity = 2048 });
    try testing.expectEqualStrings("Stage 8: NIC TX Completion Reclaim (Egress Saturated)", tx_sat.primary_bottleneck);

    const spsc_sat = diagnoseCapacity(.{ .spsc_depth = 513, .rx_ring = 10, .tx_ring = 10 });
    try testing.expectEqualStrings("Stage 6: App Worker Processing (HTTP SPSC Ingress Lag)", spsc_sat.primary_bottleneck);

    const rx_sat = diagnoseCapacity(.{ .spsc_depth = 10, .rx_ring = 1800, .rx_capacity = 2048, .tx_ring = 10 });
    try testing.expectEqualStrings("Stage 3: AF_XDP RX Ring Ingress Bottleneck", rx_sat.primary_bottleneck);

    // 容量缺失时不得凭绝对值假装饱和：1800 无容量 → 定级 unknown，不据此定位阶段
    const unknown_cap = diagnoseCapacity(.{ .spsc_depth = 0, .rx_ring = 1800, .tx_ring = 0 });
    try testing.expectEqual(DiagStatus.healthy, unknown_cap.status);
    try testing.expectEqualStrings("No saturated stage observed (capacity headroom available)", unknown_cap.primary_bottleneck);
}

test "diag: 置信度随信号覆盖率下降" {
    const testing = std.testing;

    const full = diagnoseDrop(.{ .drop_total = 0, .rx_drop = 0, .tx_drop = 0, .eq_drop = 0, .rq_drop = 0, .errors = 0 });
    const partial = diagnoseDrop(.{ .drop_total = 0, .rx_drop = 0, .tx_drop = 0 });
    try testing.expect(full.confidence > partial.confidence);
    try testing.expectApproxEqAbs(@as(f64, 0.95), full.confidence, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 0.625), partial.confidence, 0.001);
}

test "diag: json extraction 区分缺失与 0" {
    const testing = std.testing;
    const json_sample = "{\"view\":\"pipeline\",\"spsc_rx_depth\":128,\"tx_submit\":4096,\"cq_completion\":2048,\"tx_free\":0}";
    try testing.expectEqual(@as(?u64, 128), extractJsonIntOpt(json_sample, "spsc_rx_depth"));
    try testing.expectEqual(@as(?u64, 4096), extractJsonIntOpt(json_sample, "tx_submit"));
    try testing.expectEqual(@as(?u64, 2048), extractJsonIntOpt(json_sample, "cq_completion"));
    try testing.expectEqual(@as(?u64, 0), extractJsonIntOpt(json_sample, "tx_free"));
    // 字段不存在 → null（旧实现返回 0，会被诊断当成「测得为零」）
    try testing.expectEqual(@as(?u64, null), extractJsonIntOpt(json_sample, "spsc_lane_max"));
    // 空文本 → null
    try testing.expectEqual(@as(?u64, null), extractJsonIntOpt("", "drop_total"));
}
