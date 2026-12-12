//! 环容量 / Lend 仲裁遥测与 SPSC 摘要渲染（纯视图格式化）。
//!
//! 容量唯一来源是 daemon `show queue`；取不到即 null，绝不伪造百分比。

const std = @import("std");
const os_paths = @import("../os_paths.zig");
const out = @import("../output.zig");
const format = @import("../format.zig");
const text = @import("common_text.zig");
const query_transport = @import("query_transport.zig");
const queryUds = query_transport.queryUds;
const readFileAlloc = text.readFileAlloc;
const parseLaneQueueId = text.parseLaneQueueId;
const extractPops = text.extractPops;

/// 环容量信息。唯一可信来源是 daemon `show queue` 下发的 rx/tx/fill/comp_capacity
/// （取自 daemon TOML 的 af_xdp_*_entries）。取不到即 null，绝不回退到 CLI 假设值。
pub const RingCapacities = struct {
    rx: ?f64 = null,
    tx: ?f64 = null,
    fill: ?f64 = null,
    comp: ?f64 = null,

    /// 是否存在任一可用容量（用于决定是否输出容量来源提示）。
    pub fn anyKnown(self: RingCapacities) bool {
        return self.rx != null or self.tx != null or self.fill != null or self.comp != null;
    }

    /// 占用率；容量未知时返回 null（调用方不得渲染百分比/进度条）。
    pub fn pct(occupancy: u64, capacity: ?f64) ?f64 {
        const cap = capacity orelse return null;
        if (cap <= 0.0) return null;
        return (@as(f64, @floatFromInt(occupancy)) * 100.0) / cap;
    }
};

/// 环占用行后缀：容量已知→百分比条；容量未知→显式标注，绝不伪造百分比。
pub fn ringBarSuffix(buf: []u8, occupancy: u64, capacity: ?f64, width: usize) []const u8 {
    const pct = RingCapacities.pct(occupancy, capacity) orelse return "容量未知（daemon 未下发 capacity）";
    return @import("../format.zig").renderBar(buf, pct, width);
}

/// UMEM Lend 仲裁遥测。唯一可信源：daemon `show tx` 的 `lend_*` 键。
/// 关键约束：zlstack 侧 `LendArbiter` 只有 count/free/high_watermark/low_watermark/mode/switches，
/// **没有 hit/spill 计数**，因此“零拷贝命中率”不可计算：available=false 时必须显式标注，
/// 不得渲染 0% 的伪健康值（旧 cc-stats 正是读不存在的 lend_hit/lend_spill 导致健康判定被绕过）。
pub const LendTelemetry = struct {
    available: bool = false,
    active: bool = false,
    /// 0=copy(SHM 批量通道) 1=zero_copy(UMEM 直写) 其余=旧 daemon 未发布
    mode: u64 = 255,
    free: u64 = 0,
    count: u64 = 0,
    high: u64 = 0,
    low: u64 = 0,
    switches: u64 = 0,

    /// 借出池空闲比例；不可用或池大小为 0 时 null（调用方不得渲染百分比）。
    pub fn freeRatio(self: LendTelemetry) ?f64 {
        if (!self.available or self.count == 0) return null;
        return @as(f64, @floatFromInt(self.free)) * 100.0 / @as(f64, @floatFromInt(self.count));
    }

    /// 池压力：仲裁器在工作，但空闲块已落到 low 水线以下（被迫走拷贝路径）。
    pub fn poolPressure(self: LendTelemetry) bool {
        if (!self.available or !self.active or self.count == 0) return false;
        return self.mode == 0 and self.low > 0 and self.free <= self.low;
    }
};

/// 解析 `show tx` 中的 lend 段；`lend_mode` 缺失即认为 daemon 未下发该遥测。
pub fn parseLendTelemetry(tx_str: []const u8) LendTelemetry {
    const mode_opt = format.parseKvIntOpt(tx_str, "lend_mode");
    if (mode_opt == null) return .{};
    return .{
        .available = true,
        .active = format.parseKvInt(tx_str, "lend_active") != 0,
        .mode = mode_opt.?,
        .free = format.parseKvInt(tx_str, "lend_free"),
        .count = format.parseKvInt(tx_str, "lend_count"),
        .high = format.parseKvInt(tx_str, "lend_high"),
        .low = format.parseKvInt(tx_str, "lend_low"),
        .switches = format.parseKvInt(tx_str, "lend_switches"),
    };
}

/// lend_mode 取值口径（与 zlstack-abi `shm_pool.LendTxMode` 对齐）。
pub fn lendModeLabel(mode: u64) []const u8 {
    return switch (mode) {
        1 => "zero_copy (UMEM direct write)",
        0 => "copy (SHM batch channel)",
        else => "unpublished (legacy daemon)",
    };
}

/// 从 daemon `show queue` 获取真实环容量；不可达或字段缺失的维度保持 null。
pub fn queryRingCapacities(allocator: std.mem.Allocator, sock_path: []const u8) RingCapacities {
    const resp = queryUds(allocator, sock_path, "show queue") orelse return .{};
    defer allocator.free(resp);

    const rx = format.parseKvInt(resp, "rx_capacity");
    const tx = format.parseKvInt(resp, "tx_capacity");
    const fill = format.parseKvInt(resp, "fill_capacity");
    const comp = format.parseKvInt(resp, "comp_capacity");

    return .{
        .rx = if (rx > 0) @floatFromInt(rx) else null,
        .tx = if (tx > 0) @floatFromInt(tx) else null,
        .fill = if (fill > 0) @floatFromInt(fill) else null,
        .comp = if (comp > 0) @floatFromInt(comp) else null,
    };
}

/// 渲染 SPSC 队列摘要。数据源优先级：daemon UDS `show app-runtime`（已下发 SPSC_LANES）
/// → 本地文件回退。返回是否取得有效遥测（false 时调用方不得当作健康零值）。
/// 被 top.zig 和 pipeline.zig 共享调用。
pub fn renderSpscQueueSummary(allocator: std.mem.Allocator, sock_path: []const u8) bool {
    const uds_content = queryUds(allocator, sock_path, "show app-runtime");
    defer if (uds_content) |c| allocator.free(c);
    const file_content: ?[]u8 = if (uds_content == null)
        readFileAlloc(allocator, os_paths.app_runtime_fallback, 16384)
    else
        null;
    defer if (file_content) |c| allocator.free(c);

    const content = uds_content orelse file_content orelse {
        out.print("  {s}(无 app-runtime 遥测：UDS(show app-runtime) 与本地文件均不可用){s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
        return false;
    };

    const marker = "SPSC_LANES=";
    const start_idx = std.mem.indexOf(u8, content, marker) orelse {
        out.print("  {s}(app-runtime 未包含 SPSC_LANES 字段){s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
        return false;
    };
    const slice = content[start_idx + marker.len ..];
    const end_idx = std.mem.indexOfScalar(u8, slice, ' ') orelse slice.len;
    const lanes_str = slice[0..end_idx];

    var queue_pops = [_]u64{0} ** 16;
    var max_queue_seen: usize = 0;

    var lane_it = std.mem.tokenizeScalar(u8, lanes_str, ',');
    while (lane_it.next()) |token| {
        // 例如 "q0:depth=0:max=7:pops=8"：队列号解析与 parseLanes 同源
        if (parseLaneQueueId(token)) |q_raw| {
            const q_idx: usize = q_raw;
            if (q_idx < queue_pops.len) {
                queue_pops[q_idx] += extractPops(token);
                if (q_idx >= max_queue_seen) max_queue_seen = q_idx + 1;
            }
        }
    }

    if (max_queue_seen == 0) {
        out.print("  {s}(SPSC_LANES 无有效 lane 数据){s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
        return false;
    }

    var total_pops: u64 = 0;
    for (0..max_queue_seen) |q| {
        total_pops += queue_pops[q];
    }

    for (0..max_queue_seen) |q| {
        var b: [32]u8 = undefined;
        var bar: [128]u8 = undefined;
        const pops = queue_pops[q];
        if (total_pops == 0) {
            // 无调度活动时不得伪造均分条
            out.print("  [Queue {d}] {s:<10} pops  {s}(无调度活动){s}\n", .{
                q, format.formatCount(&b, pops), format.ansi(.dim), format.ansi(.reset),
            });
            continue;
        }
        const p: f64 = @as(f64, @floatFromInt(pops)) * 100.0 / @as(f64, @floatFromInt(total_pops));
        out.print("  [Queue {d}] {s:<10} pops  {s}  (Worker {d} / Shard {d})\n", .{
            q,
            format.formatCount(&b, pops),
            format.renderBar(&bar, p, format.BAR_WIDTH_NARROW),
            q,
            q,
        });
    }
    return true;
}

pub fn jsonU64OrNull(dst: []u8, v: ?u64) []const u8 {
    const n = v orelse return "null";
    return std.fmt.bufPrint(dst, "{d}", .{n}) catch "null";
}

pub fn jsonF64OrNull(dst: []u8, v: ?f64) []const u8 {
    const x = v orelse return "null";
    return std.fmt.bufPrint(dst, "{d:.3}", .{x}) catch "null";
}

pub fn jsonEscapeInto(dst: []u8, s: []const u8) []const u8 {
    const n = text.jsonEscapeCopy(dst, s) orelse return "";
    return dst[0..n];
}
