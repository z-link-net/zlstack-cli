//! 视图健康判定阈值的唯一定义处。
//!
//! 存在理由：此前同类阈值以裸魔术数散落在 diag / cc-stats / conn-stats / format 里
//! （1024 / 512 / 2048 / 50000 / 100 / 1000…），既无法按现场容量调参，也让「占用 1024」
//! 这种绝对值在 2048 深度环与 65536 深度环上含义完全不同。本模块收口两件事：
//!   1. 每个阈值有名、有单位、有出处注释；
//!   2. 环/队列类阈值一律按 daemon 下发的容量换算百分比——**容量未知即不可判定**，
//!      返回 null 而不是退化成 0 或某个 CLI 假设值（与 RingCapacities 的纪律一致）。
//! 覆盖入口：环境变量 `ZLSTACK_CLI_THRESHOLDS="ring_warn_pct=60,tx_invalid_warn=200"`。
const std = @import("std");

pub const Thresholds = struct {
    // ── 环与队列占用（按容量百分比判定）────────────────────────────────
    /// 达到该百分比视为“开始积压”，提示但不判 unhealthy。
    ring_warn_pct: f64 = 50.0,
    /// 达到该百分比视为“接近饱和”，计入不健康。
    ring_saturation_pct: f64 = 85.0,
    /// tx_submit 与 cq_completion 差额占 TX 容量的比例：超过即 completion 回收跟不上。
    tx_backlog_warn_pct: f64 = 25.0,

    // ── SPSC 深度（daemon 未下发 lane 容量时的绝对兜底）─────────────────
    /// 仅在 `SPSC_LANES` 未给出 max 时使用；给出 max 时一律按百分比判定。
    spsc_depth_warn: u64 = 512,
    /// SPSC 投递队列峰值深度：elevated 只做着色提示，warn 计入背压。
    spsc_delivery_elevated: u64 = 64,
    spsc_delivery_warn: u64 = 256,
    /// SPSC lane 占用百分比着色阈值（lane 下发 max 时按百分比，不看绝对值）。
    lane_warn_pct: f64 = 50.0,
    lane_saturation_pct: f64 = 80.0,

    // ── 计数类（绝对值，单位=次/条）─────────────────────────────────────
    /// TX 无效描述符累计：超过视为生命周期存在问题。
    tx_invalid_warn: u64 = 100,
    /// 活跃连接数：达到 elevated 只做提示，达到 warn 视为容量风险。
    conn_live_elevated: u64 = 10_000,
    conn_live_warn: u64 = 50_000,
    /// 待关闭 / 待 accept 积压条数。
    conn_pending_warn: u64 = 100,
    /// UMEM lend 水位切换次数：超过提示迟滞带可能过窄（仅提示，不判 unhealthy）。
    lend_flapping_switches: u64 = 1_000,
};

/// 生效中的阈值。默认即结构体默认值；`applyOverrides` 用于 env 覆盖。
/// CLI 是单线程一次性进程，这里不做原子保护（与既有 g_health 口径一致）。
pub var current: Thresholds = .{};

/// 占用等级。`unknown` 专用于「容量未知」：不得据此判健康或不健康。
pub const Level = enum { unknown, ok, warn, saturated };

/// 绝对占用 → 百分比。容量缺失或为 0 时返回 null（不是 0%）。
pub fn occupancyPct(occupancy: u64, capacity: ?u64) ?f64 {
    const cap = capacity orelse return null;
    if (cap == 0) return null;
    return @as(f64, @floatFromInt(occupancy)) * 100.0 / @as(f64, @floatFromInt(cap));
}

/// 按容量百分比定级；容量未知 → `unknown`（调用方必须显式渲染“不可判定”）。
pub fn ringLevel(occupancy: u64, capacity: ?u64) Level {
    const pct = occupancyPct(occupancy, capacity) orelse return .unknown;
    if (pct >= current.ring_saturation_pct) return .saturated;
    if (pct >= current.ring_warn_pct) return .warn;
    return .ok;
}

/// 已算出百分比的场景（如 SPSC lane）直接定级；调用方必须自己保证 pct 可信，
/// 容量未知时不应调用本函数（应走 `ringLevel`，它会把 unknown 显式区分出来）。
pub fn pctLevel(pct: f64, warn_pct: f64, saturation_pct: f64) Level {
    if (pct >= saturation_pct) return .saturated;
    if (pct >= warn_pct) return .warn;
    return .ok;
}

/// 计数类阈值定级：elevated = 提示档，warn = 告警档。
pub fn countLevel(value: u64, elevated: u64, warn: u64) Level {
    if (value >= warn) return .saturated;
    if (value >= elevated) return .warn;
    return .ok;
}

/// tx_submit 领先 cq_completion 的差额是否已构成 completion 回收瓶颈。
/// 有 TX 容量时按百分比判定；无容量时退化为「差额必须为 0」这一保守口径
/// （差额非 0 在稳态下本就该回收完，不做绝对值猜测）。
pub fn txBacklogStalled(tx_submit: u64, cq_completion: u64, tx_capacity: ?u64) bool {
    if (tx_submit <= cq_completion) return false;
    const backlog = tx_submit - cq_completion;
    const cap = tx_capacity orelse return backlog > 0;
    if (cap == 0) return backlog > 0;
    return @as(f64, @floatFromInt(backlog)) * 100.0 / @as(f64, @floatFromInt(cap)) >= current.tx_backlog_warn_pct;
}

/// 深度是否构成积压：有容量按百分比，无容量用绝对兜底阈值。
pub fn spscBacklogged(depth: u64, lane_capacity: ?u64) bool {
    if (lane_capacity) |cap| {
        if (cap > 0) {
            return ringLevel(depth, cap) != .ok;
        }
    }
    return depth >= current.spsc_depth_warn;
}

/// 解析并应用覆盖项，返回成功应用的条数。
/// 格式：`key=value` 以 `,` 或 `;` 分隔；未知 key、非法数值一律忽略（不 panic、不误改）。
pub fn applyOverrides(spec: []const u8) usize {
    var applied: usize = 0;
    var it = std.mem.tokenizeAny(u8, spec, ",; \t");
    while (it.next()) |item| {
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        const key = item[0..eq];
        const val = item[eq + 1 ..];
        inline for (std.meta.fields(Thresholds)) |f| {
            // 不写 continue：inline for 里的 continue 是 comptime 控制流，
            // 放在运行时块里 Zig 0.16 直接拒绝编译。
            if (std.mem.eql(u8, f.name, key)) {
                if (setField(&current, f.name, val)) applied += 1;
            }
        }
    }
    return applied;
}

/// 按字段类型写入单个覆盖项，返回是否真正生效。
fn setField(target: *Thresholds, comptime name: []const u8, val: []const u8) bool {
    switch (@FieldType(Thresholds, name)) {
        f64 => {
            @field(target, name) = std.fmt.parseFloat(f64, val) catch return false;
            return true;
        },
        u64 => {
            @field(target, name) = std.fmt.parseInt(u64, val, 10) catch return false;
            return true;
        },
        else => return false,
    }
}

/// 从环境变量读取覆盖（main 启动时调用一次）。返回应用的条数。
pub fn applyEnvOverrides() usize {
    const env = std.c.getenv("ZLSTACK_CLI_THRESHOLDS") orelse return 0;
    const spec = std.mem.span(env);
    if (spec.len == 0) return 0;
    return applyOverrides(spec);
}

/// 渲染用：把等级转成可读标签（unknown 必须显式出现，不能被读成 ok）。
pub fn levelLabel(level: Level) []const u8 {
    return switch (level) {
        .unknown => "unknown (容量未下发)",
        .ok => "ok",
        .warn => "warn",
        .saturated => "saturated",
    };
}

test "thresholds: 容量未知即不可判定，绝不退化为 0%" {
    const testing = std.testing;
    try testing.expectEqual(@as(?f64, null), occupancyPct(1024, null));
    try testing.expectEqual(@as(?f64, null), occupancyPct(1024, 0));
    try testing.expectEqual(Level.unknown, ringLevel(1024, null));
    try testing.expectApproxEqAbs(@as(f64, 50.0), occupancyPct(1024, 2048).?, 0.001);
}

test "thresholds: 同一占用在不同容量下定级不同" {
    const testing = std.testing;
    // 1024/2048 = 50% → warn；1024/65536 ≈ 1.6% → ok。
    try testing.expectEqual(Level.warn, ringLevel(1024, 2048));
    try testing.expectEqual(Level.ok, ringLevel(1024, 65_536));
    try testing.expectEqual(Level.saturated, ringLevel(1800, 2048));
}

test "thresholds: tx backlog 按容量比例，容量缺失时保守要求差额归零" {
    const testing = std.testing;
    // 差额 100：无容量 → 判停滞（保守）；2048 容量下 4.9% → 不判；256 容量下 39% → 判。
    try testing.expectEqual(true, txBacklogStalled(1100, 1000, null));
    try testing.expectEqual(false, txBacklogStalled(1100, 1000, 2048));
    try testing.expectEqual(true, txBacklogStalled(1100, 1000, 256));
    // submit <= completion 永远不算积压
    try testing.expectEqual(false, txBacklogStalled(1000, 1000, 256));
    try testing.expectEqual(false, txBacklogStalled(900, 1000, 256));
}

test "thresholds: pctLevel / countLevel 分档边界" {
    const testing = std.testing;
    try testing.expectEqual(Level.ok, pctLevel(49.9, 50.0, 85.0));
    try testing.expectEqual(Level.warn, pctLevel(50.0, 50.0, 85.0));
    try testing.expectEqual(Level.saturated, pctLevel(85.0, 50.0, 85.0));
    try testing.expectEqual(Level.ok, countLevel(63, 64, 256));
    try testing.expectEqual(Level.warn, countLevel(64, 64, 256));
    try testing.expectEqual(Level.saturated, countLevel(256, 64, 256));
}

test "thresholds: env 覆盖后所有视图阈值一起变（单一来源）" {
    const testing = std.testing;
    defer current = .{};
    const applied = applyOverrides("lane_warn_pct=70,spsc_delivery_warn=1024");
    try testing.expectEqual(@as(usize, 2), applied);
    try testing.expectEqual(Level.ok, pctLevel(60.0, current.lane_warn_pct, current.lane_saturation_pct));
    // countLevel 用 >= 语义：1024 恰好触到覆盖后的 warn 线，即告警档
    try testing.expectEqual(Level.saturated, countLevel(1024, current.spsc_delivery_elevated, current.spsc_delivery_warn));
    try testing.expectEqual(Level.warn, countLevel(1000, current.spsc_delivery_elevated, current.spsc_delivery_warn));
}

test "thresholds: override 生效，未知键与非法值被忽略" {
    const testing = std.testing;
    defer current = .{};

    const applied = applyOverrides("ring_warn_pct=80,bogus_key=1,tx_invalid_warn=notanumber,conn_live_warn=99999");
    try testing.expectEqual(@as(usize, 2), applied);
    try testing.expectApproxEqAbs(@as(f64, 80.0), current.ring_warn_pct, 0.001);
    try testing.expectEqual(@as(u64, 99_999), current.conn_live_warn);
    // 未被覆盖的键保持默认
    try testing.expectEqual(@as(u64, 100), current.tx_invalid_warn);
    // 覆盖后的定级跟着变：80/100 = 80% 在新 warn 线下不再算 warn 以下
    try testing.expectEqual(Level.warn, ringLevel(80, 100));
}
