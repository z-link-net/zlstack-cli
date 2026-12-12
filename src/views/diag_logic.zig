//! 诊断判定纯逻辑：信号结构、阈值判定与结论生成。
//!
//! 从 views/diag.zig 拆出（视图层去重）。这里不做 UDS 查询、不写输出，
//! 便于脱离 allocator/IO 单测。

const std = @import("std");
const format = @import("../format.zig");
const common = @import("common.zig");
const thresholds = @import("../thresholds.zig");

pub const DiagStatus = enum {
    /// 信号足够且未触阈值
    healthy,
    /// 信号足够且触发了某条瓶颈规则
    bottleneck,
    /// 核心信号缺失到无法判定 —— 必须原样呈现，不得由 CLI 猜测
    unknown,

    pub fn label(self: DiagStatus) []const u8 {
        return switch (self) {
            .healthy => "HEALTHY",
            .bottleneck => "BOTTLENECK",
            .unknown => "INDETERMINATE",
        };
    }

    pub fn jsonName(self: DiagStatus) []const u8 {
        return switch (self) {
            .healthy => "healthy",
            .bottleneck => "bottleneck",
            .unknown => "unknown",
        };
    }

    pub fn ansi(self: DiagStatus) []const u8 {
        return switch (self) {
            .healthy => format.ansi(.green),
            .bottleneck => format.ansi(.red),
            .unknown => format.ansi(.yellow),
        };
    }
};

pub const DiagResult = struct {
    status: DiagStatus,
    primary_bottleneck: []const u8,
    confidence: f64,
    next_command: []const u8,
    /// 缺失的核心信号名（逗号分隔）。固定缓冲是为了让 diagnose* 保持无分配纯函数
    /// ——它们要在渲染期被直接调用，也要能被单测脱离 allocator 覆盖。
    missing: [112]u8 = undefined,
    missing_len: usize = 0,

    pub fn missingText(self: *const DiagResult) []const u8 {
        return self.missing[0..self.missing_len];
    }
};

fn markMissing(r: *DiagResult, name: []const u8) void {
    const need = name.len + if (r.missing_len > 0) @as(usize, 1) else 0;
    if (r.missing_len + need > r.missing.len) return; // 缓冲写满只丢记录，不影响判定
    if (r.missing_len > 0) {
        r.missing[r.missing_len] = ',';
        r.missing_len += 1;
    }
    @memcpy(r.missing[r.missing_len..][0..name.len], name);
    r.missing_len += name.len;
}

/// 置信度由信号覆盖率推导：全覆盖 0.95，每缺一份按比例下降，下限 0.30。
/// 旧实现对半缺数据仍报 0.94~0.99，读者会把猜测当成测得的结论。
fn confidenceOf(present: usize, total: usize) f64 {
    if (total == 0) return 0.0;
    const p = @as(f64, @floatFromInt(present)) / @as(f64, @floatFromInt(total));
    return 0.30 + 0.65 * p;
}

/// 可选计数的 JSON 片段：缺失输出 `null` 而不是 `0`，机读侧才能区分两者。
pub const optJsonU64 = common.jsonU64OrNull;

/// 占用量的可读口径：容量已知给 `occ/cap (pct%)`，容量未知明写「容量未下发」，
/// 绝不退化成 `occ/0 (0%)`——那会被读成「占用为 0」。
pub fn occText(dst: *[64]u8, occ: ?u64, cap: ?u64) []const u8 {
    const o = occ orelse return "n/a (未采到)";
    const c = cap orelse return std.fmt.bufPrint(dst, "{d} (容量未下发)", .{o}) catch "n/a";
    const pct = thresholds.occupancyPct(o, c) orelse return std.fmt.bufPrint(dst, "{d}", .{o}) catch "n/a";
    return std.fmt.bufPrint(dst, "{d}/{d} ({d:.1}%)", .{ o, c, pct }) catch "n/a";
}

/// 文本侧展示：缺失一律 "n/a"，与 JSON 侧的 null 同义（都不能被读成 0）。
pub fn dispOpt(v: ?u64, s: []const u8) []const u8 {
    return if (v == null) "n/a" else s;
}

/// 渲染用源标记：让「检查 1…完成」不再对不可达的数据源说谎。
pub fn srcLabel(ok: bool) []const u8 {
    return if (ok) "完成" else "不可用（该数据源未被采集）";
}

// ============================================================================
// 1) 延迟链路诊断 (diag-latency)
// ============================================================================

pub const LatencySignals = struct {
    comp_occupancy: ?u64 = null,
    comp_capacity: ?u64 = null,
    tx_occupancy: ?u64 = null,
    tx_capacity: ?u64 = null,
    spsc_depth: ?u64 = null,
    /// SPSC lane 深度上限：daemon 目前未在 pipeline-json 下发，缺省时
    /// 由 thresholds 的绝对兜底值判定（见 thresholds.spsc_depth_warn 注释）。
    spsc_capacity: ?u64 = null,
    cq_completion: ?u64 = null,
    tx_submit: ?u64 = null,
};

/// 参与定性的核心信号数量与「至少需要几个才允许下结论」。
const LATENCY_CORE: usize = 5; // comp_occupancy / tx_occupancy / spsc_depth / tx_submit / cq_completion
const LATENCY_MIN: usize = 3;
const DROP_CORE: usize = 6;
const DROP_MIN: usize = 3;
const CAPACITY_CORE: usize = 3;
const CAPACITY_MIN: usize = 2;

pub fn diagnoseLatency(sig: LatencySignals) DiagResult {
    var r = DiagResult{
        .status = .unknown,
        .primary_bottleneck = "",
        .confidence = 0.0,
        .next_command = "zlstack-cli latency",
    };
    var present: usize = 0;
    const core = [_]struct { name: []const u8, v: ?u64 }{
        .{ .name = "completion_ring_occupancy", .v = sig.comp_occupancy },
        .{ .name = "tx_ring_occupancy", .v = sig.tx_occupancy },
        .{ .name = "spsc_rx_depth", .v = sig.spsc_depth },
        .{ .name = "tx_submit", .v = sig.tx_submit },
        .{ .name = "cq_completion", .v = sig.cq_completion },
    };
    for (core) |c| {
        if (c.v == null) {
            markMissing(&r, c.name);
            continue;
        }
        present += 1;
    }
    r.confidence = confidenceOf(present, LATENCY_CORE);

    if (present < LATENCY_MIN) {
        r.status = .unknown;
        r.primary_bottleneck = "Indeterminate (insufficient latency telemetry to judge)";
        r.next_command = "zlstack-cli pipeline";
        return r;
    }

    // 规则 1：completion 回收停滞 —— tx_submit 领先 cq_completion 的差额按 TX 容量定级
    const backlog_stalled = if (sig.tx_submit != null and sig.cq_completion != null)
        thresholds.txBacklogStalled(sig.tx_submit.?, sig.cq_completion.?, sig.tx_capacity)
    else
        false;
    const comp_level = if (sig.comp_occupancy) |o| thresholds.ringLevel(o, sig.comp_capacity) else thresholds.Level.unknown;
    if (backlog_stalled or comp_level == .saturated) {
        r.status = .bottleneck;
        r.primary_bottleneck = "TX Completion Reclaim Starvation (NIC DMA / Completion Ring Backpressure)";
        r.next_command = "scripts/diag/collect_tx_bottleneck.sh";
        return r;
    }
    // 规则 2：SPSC 积压 —— 协议侧处理跟不上入队
    const spsc_backlogged = if (sig.spsc_depth) |d| thresholds.spscBacklogged(d, sig.spsc_capacity) else false;
    if (spsc_backlogged) {
        r.status = .bottleneck;
        r.primary_bottleneck = "SPSC Pipeline Buffer Congestion (Worker Processing Lag)";
        r.next_command = "zlstack-cli pipeline";
        return r;
    }
    // 规则 3：TX 环接近饱和 —— 驱动出向背压
    const tx_level = if (sig.tx_occupancy) |o| thresholds.ringLevel(o, sig.tx_capacity) else thresholds.Level.unknown;
    if (tx_level == .saturated) {
        r.status = .bottleneck;
        r.primary_bottleneck = "AF_XDP TX Ring Full (Driver Egress Saturated)";
        r.next_command = "zlstack-cli tx";
        return r;
    }

    r.status = .healthy;
    r.primary_bottleneck = "None (no latency bottleneck signal above threshold)";
    r.next_command = "zlstack-cli latency";
    return r;
}

pub const DropSignals = struct {
    drop_total: ?u64 = null,
    rx_drop: ?u64 = null,
    tx_drop: ?u64 = null,
    eq_drop: ?u64 = null,
    rq_drop: ?u64 = null,
    errors: ?u64 = null,
};

pub fn diagnoseDrop(sig: DropSignals) DiagResult {
    var r = DiagResult{
        .status = .unknown,
        .primary_bottleneck = "",
        .confidence = 0.0,
        .next_command = "zlstack-cli drop",
    };
    var present: usize = 0;
    const core = [_]struct { name: []const u8, v: ?u64 }{
        .{ .name = "drop_total", .v = sig.drop_total },
        .{ .name = "rx_drop", .v = sig.rx_drop },
        .{ .name = "tx_drop", .v = sig.tx_drop },
        .{ .name = "event_queue_drop", .v = sig.eq_drop },
        .{ .name = "rx_queue_drop", .v = sig.rq_drop },
        .{ .name = "errors", .v = sig.errors },
    };
    for (core) |c| {
        if (c.v == null) {
            markMissing(&r, c.name);
            continue;
        }
        present += 1;
    }
    r.confidence = confidenceOf(present, DROP_CORE);

    // drop_total 缺失时禁止下任何结论：旧实现正是从这里把「没采到」读成「零丢包，健康」。
    const total = sig.drop_total orelse {
        r.status = .unknown;
        r.primary_bottleneck = "Indeterminate (drop_total unavailable; cannot assert zero-drop)";
        return r;
    };
    if (present < DROP_MIN) {
        r.status = .unknown;
        r.primary_bottleneck = "Indeterminate (insufficient drop telemetry to judge)";
        return r;
    }

    if ((sig.eq_drop orelse 0) > 0) {
        r.status = .bottleneck;
        r.primary_bottleneck = "Event Queue Buffer Overflow (Protocol Shard Worker Depleted)";
        r.next_command = "zlstack-cli drop";
        return r;
    }
    if ((sig.rq_drop orelse 0) > 0) {
        r.status = .bottleneck;
        r.primary_bottleneck = "AF_XDP RX Ring Overflow (Ingress Packets Dropped by Kernel/NIC)";
        r.next_command = "zlstack-cli ring-depth";
        return r;
    }
    if ((sig.rx_drop orelse 0) > 0 or (sig.errors orelse 0) > 0) {
        r.status = .bottleneck;
        r.primary_bottleneck = "NIC Driver Layer Packet Loss or Checksum Error";
        // 原先给的是 `ethtool -S <iface>`：占位符没被解析，用户照抄必然失败。
        // 网卡层计数的权威入口是本 CLI 的 nic 视图（它自己会取接口名）。
        r.next_command = "zlstack-cli nic";
        return r;
    }
    if ((sig.tx_drop orelse 0) > 0) {
        r.status = .bottleneck;
        r.primary_bottleneck = "TX Ring Descriptors Invalid or Send Failure";
        r.next_command = "zlstack-cli tx";
        return r;
    }
    if (total > 0) {
        r.status = .bottleneck;
        r.primary_bottleneck = "Protocol Layer Drop (Malformed / Unsupported Frame / Listener Miss)";
        r.next_command = "zlstack-cli drop";
        return r;
    }

    r.status = .healthy;
    r.primary_bottleneck = "No drop observed (all drop counters measured at zero)";
    r.next_command = "zlstack-cli drop";
    return r;
}

pub const CapacitySignals = struct {
    spsc_depth: ?u64 = null,
    spsc_capacity: ?u64 = null,
    rx_ring: ?u64 = null,
    rx_capacity: ?u64 = null,
    tx_ring: ?u64 = null,
    tx_capacity: ?u64 = null,
};

pub fn diagnoseCapacity(sig: CapacitySignals) DiagResult {
    var r = DiagResult{
        .status = .unknown,
        .primary_bottleneck = "",
        .confidence = 0.0,
        .next_command = "zlstack-cli capacity",
    };
    var present: usize = 0;
    const core = [_]struct { name: []const u8, v: ?u64 }{
        .{ .name = "spsc_rx_depth", .v = sig.spsc_depth },
        .{ .name = "rx_ring_occupancy", .v = sig.rx_ring },
        .{ .name = "tx_ring_occupancy", .v = sig.tx_ring },
    };
    for (core) |c| {
        if (c.v == null) {
            markMissing(&r, c.name);
            continue;
        }
        present += 1;
    }
    r.confidence = confidenceOf(present, CAPACITY_CORE);

    if (present < CAPACITY_MIN) {
        r.status = .unknown;
        r.primary_bottleneck = "Indeterminate (insufficient capacity telemetry to judge)";
        r.next_command = "zlstack-cli ring-depth";
        return r;
    }

    // 出向饱和优先（Stage 8），其次协议处理（Stage 6），最后入向环（Stage 3）
    const tx_level = if (sig.tx_ring) |o| thresholds.ringLevel(o, sig.tx_capacity) else thresholds.Level.unknown;
    if (tx_level == .saturated) {
        r.status = .bottleneck;
        r.primary_bottleneck = "Stage 8: NIC TX Completion Reclaim (Egress Saturated)";
        r.next_command = "zlstack-cli tx";
        return r;
    }
    if (sig.spsc_depth) |d| {
        if (thresholds.spscBacklogged(d, sig.spsc_capacity)) {
            r.status = .bottleneck;
            r.primary_bottleneck = "Stage 6: App Worker Processing (HTTP SPSC Ingress Lag)";
            r.next_command = "zlstack-cli pipeline";
            return r;
        }
    }
    const rx_level = if (sig.rx_ring) |o| thresholds.ringLevel(o, sig.rx_capacity) else thresholds.Level.unknown;
    if (rx_level == .saturated) {
        r.status = .bottleneck;
        r.primary_bottleneck = "Stage 3: AF_XDP RX Ring Ingress Bottleneck";
        r.next_command = "zlstack-cli flow";
        return r;
    }

    r.status = .healthy;
    r.primary_bottleneck = "No saturated stage observed (capacity headroom available)";
    r.next_command = "zlstack-cli capacity";
    return r;
}
