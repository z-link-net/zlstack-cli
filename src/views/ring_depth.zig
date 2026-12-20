//! 环形缓冲区深度全景：硬件环、SPSC 投递队列、Lane 分队列。
const std = @import("std");
const os_paths = @import("../os_paths.zig");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;
const readFileAlloc = common.readFileAlloc;
const extractField = common.extractField;
const thresholds = @import("../thresholds.zig");

/// SPSC 投递峰值深度着色：阈值取自 thresholds，elevated 黄 / warn 红。
fn deliveryDepthColor(value: u64) []const u8 {
    return switch (thresholds.countLevel(value, thresholds.current.spsc_delivery_elevated, thresholds.current.spsc_delivery_warn)) {
        .saturated => format.ansi(.red),
        .warn => format.ansi(.yellow),
        else => format.ansi(.dim),
    };
}

/// SPSC lane 占用着色：lane 有 max（百分比可信）时才用；阈值取自 thresholds。
fn lanePctColor(pct: f64) []const u8 {
    return switch (thresholds.pctLevel(pct, thresholds.current.lane_warn_pct, thresholds.current.lane_saturation_pct)) {
        .saturated => format.ansi(.red),
        .warn => format.ansi(.yellow),
        else => format.ansi(.green),
    };
}

// 环容量只信 daemon `show queue` 下发值（见 common.queryRingCapacities）。

// ============================================================================
// lane 解析的唯一来源在 views/common.zig：ring-depth 的文本分支、JSON 分支与
// top/pipeline 的 SPSC 摘要都走它，避免「同一个 daemon 串被三处各解一遍」。
pub const LaneDepth = common.LaneDepth;
const parseLanes = common.parseLanes;

pub const HealthStatus = enum { healthy, pressure, unknown };

/// 背压条目（顺序即文本分支的输出顺序）。
const Pressure = enum { comp_backlog, tx_high, cap_unknown, delivery_high };

fn pressureName(p: Pressure) []const u8 {
    return switch (p) {
        .comp_backlog => "completion_backlog",
        .tx_high => "tx_ring_high",
        .cap_unknown => "capacity_unknown",
        .delivery_high => "spsc_delivery_high",
    };
}

pub const Health = struct {
    status: HealthStatus = .healthy,
    pressures: [4]Pressure = .{ .cap_unknown, .cap_unknown, .cap_unknown, .cap_unknown },
    count: usize = 0,

    pub fn items(self: Health) []const Pressure {
        return self.pressures[0..self.count];
    }

    /// 「容量未知」是判定受限，不是背压（文本分支历来如此，裁决抽进函数后仍要保持）。
    pub fn hasPressure(self: Health) bool {
        for (self.items()) |p| {
            if (p != .cap_unknown) return true;
        }
        return false;
    }
};

/// 环深度裁决（阈值取自 thresholds，文本与 JSON 共用同一结论）。
/// `sources_ok` = 至少一个主数据源可达；全不可达时状态必须是 unknown，
/// 否则「零水位」会被读成健康——那是最难发现的一类假阴性。
pub fn judgeHealth(comp_ring: u64, tx_ring: u64, delivery_depth_max: u64, caps: common.RingCapacities, sources_ok: bool) Health {
    var h = Health{};
    if (common.RingCapacities.pct(comp_ring, caps.comp)) |comp_pct| {
        if (thresholds.pctLevel(comp_pct, thresholds.current.ring_warn_pct, thresholds.current.ring_saturation_pct) != .ok) {
            h.pressures[h.count] = .comp_backlog;
            h.count += 1;
        }
    }
    if (common.RingCapacities.pct(tx_ring, caps.tx)) |tx_pct| {
        if (thresholds.pctLevel(tx_pct, thresholds.current.ring_warn_pct, thresholds.current.ring_saturation_pct) != .ok) {
            h.pressures[h.count] = .tx_high;
            h.count += 1;
        }
    }
    if (!caps.anyKnown()) {
        h.pressures[h.count] = .cap_unknown;
        h.count += 1;
    }
    if (delivery_depth_max >= thresholds.current.spsc_delivery_warn) {
        h.pressures[h.count] = .delivery_high;
        h.count += 1;
    }
    h.status = if (!sources_ok) .unknown else if (h.hasPressure()) .pressure else .healthy;
    return h;
}

/// `?f64` → JSON 数值或 null（容量/占用率未知时绝不写 0）。
fn jsonNumOr(buf: []u8, v: ?f64) []const u8 {
    const x = v orelse return "null";
    return std.fmt.bufPrint(buf, "{d:.1}", .{x}) catch "null";
}

/// ring-depth 的 JSON：与文本分支同构下发 lane 明细、环容量、占用率、健康判定与数据源可达性。
fn renderRingDepthJson(
    allocator: std.mem.Allocator,
    rx: u64,
    tx: u64,
    fill: u64,
    comp: u64,
    mirror: u64,
    free: u64,
    depth_avg: u64,
    depth_max: u64,
    caps: common.RingCapacities,
    lanes: []const LaneDepth,
    health: Health,
    queue_ok: bool,
    tx_ok: bool,
    runtime_ok: bool,
) !void {
    var cap_buf: [4][24]u8 = undefined;
    var pct_buf: [4][24]u8 = undefined;
    const cap_rx = jsonNumOr(&cap_buf[0], caps.rx);
    const cap_tx = jsonNumOr(&cap_buf[1], caps.tx);
    const cap_fill = jsonNumOr(&cap_buf[2], caps.fill);
    const cap_comp = jsonNumOr(&cap_buf[3], caps.comp);
    const pct_rx = jsonNumOr(&pct_buf[0], common.RingCapacities.pct(rx, caps.rx));
    const pct_tx = jsonNumOr(&pct_buf[1], common.RingCapacities.pct(tx, caps.tx));
    const pct_fill = jsonNumOr(&pct_buf[2], common.RingCapacities.pct(fill, caps.fill));
    const pct_comp = jsonNumOr(&pct_buf[3], common.RingCapacities.pct(comp, caps.comp));

    var lane_doc = std.ArrayList(u8).empty;
    defer lane_doc.deinit(allocator);
    try lane_doc.appendSlice(allocator, "[");
    for (lanes, 0..) |ln, i| {
        if (i != 0) try lane_doc.append(allocator, ',');
        var pb: [24]u8 = undefined;
        try lane_doc.print(allocator, "{{\"queue\":{d},\"depth\":{d},\"max\":{d},\"pops\":{d},\"occupancy_pct\":{s}}}", .{
            ln.queue, ln.depth, ln.max, ln.pops, jsonNumOr(&pb, ln.occupancyPct()),
        });
    }
    try lane_doc.appendSlice(allocator, "]");

    var reason_buf: [128]u8 = undefined;
    var rpos: usize = 0;
    for (health.items()) |p| {
        const sep: []const u8 = if (rpos == 0) "" else ", ";
        const seg = std.fmt.bufPrint(reason_buf[rpos..], "{s}\"{s}\"", .{ sep, pressureName(p) }) catch break;
        rpos += seg.len;
    }

    var src_buf: [128]u8 = undefined;
    const unavail = common.unavailableJsonInto(&src_buf, &.{ "show queue", "show tx", "app-runtime" }, &.{ queue_ok, tx_ok, runtime_ok });

    const data_str = try std.fmt.allocPrint(allocator,
        \\{{"hw_rings":{{"rx":{d},"tx":{d},"fill":{d},"completion":{d},"mirror":{d},"free":{d}}},"delivery_queue":{{"depth_avg":{d},"depth_max":{d}}},"ring_capacity":{{"rx":{s},"tx":{s},"fill":{s},"completion":{s}}},"occupancy_pct":{{"rx":{s},"tx":{s},"fill":{s},"completion":{s}}},"lanes":{s},"has_lanes":{},"health":{{"status":"{s}","reasons":[{s}],"pressure":{}}},"sources":{{"queue":{},"tx":{},"app_runtime":{}}},"unavailable_sources":[{s}]}}
    , .{
        rx,                        tx,                  fill,                 comp,     mirror,         free,
        depth_avg,                 depth_max,           cap_rx,               cap_tx,   cap_fill,       cap_comp,
        pct_rx,                    pct_tx,              pct_fill,             pct_comp, lane_doc.items, lanes.len > 0,
        healthName(health.status), reason_buf[0..rpos], health.hasPressure(), queue_ok, tx_ok,          runtime_ok,
        unavail,
    });
    defer allocator.free(data_str);
    printJsonEnvelope("ring-depth", data_str);
}

fn healthName(s: HealthStatus) []const u8 {
    return switch (s) {
        .healthy => "healthy",
        .pressure => "pressure",
        .unknown => "unknown",
    };
}

pub fn renderRingDepth(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    const queue_opt = queryUds(allocator, sock_path, "show queue");
    const queue_str = queue_opt orelse "";
    defer if (queue_opt) |s| allocator.free(s);

    const tx_opt = queryUds(allocator, sock_path, "show tx");
    const tx_str = tx_opt orelse "";
    defer if (tx_opt) |s| allocator.free(s);

    // 优先从 UDS 获取 app-runtime，失败时回退到本地文件
    var app_runtime_owned: bool = false;
    var app_runtime: ?[]const u8 = queryUds(allocator, sock_path, "show app-runtime");
    if (app_runtime != null) {
        app_runtime_owned = true;
    } else {
        app_runtime = readFileAlloc(allocator, os_paths.app_runtime_fallback, 16384);
        if (app_runtime != null) app_runtime_owned = true;
    }
    defer if (app_runtime_owned and app_runtime != null) allocator.free(app_runtime.?);

    // 硬件环
    const rx_ring = format.parseKvInt(queue_str, "rx_ring_occupancy");
    const tx_ring = format.parseKvInt(queue_str, "tx_ring_occupancy");
    const fill_ring = format.parseKvInt(queue_str, "fill_ring_occupancy");
    const comp_ring = format.parseKvInt(queue_str, "completion_ring_occupancy");
    const mirror_ring = format.parseKvInt(queue_str, "mirror_ring_occupancy");
    const free_ring = format.parseKvInt(queue_str, "free_ring_occupancy");

    // SPSC RX 投递队列
    const delivery_depth_avg = format.parseKvInt(tx_str, "delivery_queue_depth_avg");
    const delivery_depth_max = format.parseKvInt(tx_str, "delivery_queue_depth_max");

    // P1#5: 使用 queryRingCapacities 动态获取容量，与 nic.zig 保持一致
    const ring_caps = common.queryRingCapacities(allocator, sock_path);

    if (is_json) {
        // fail-closed：全部主数据源不可达时输出显式错误状态
        if (queue_opt == null and tx_opt == null) {
            printJsonUnreachable("ring-depth", sock_path);
            return;
        }
        // lane 与容量在 JSON 里也要下发：旧实现只给 8 个绝对值，
        // 文本里看得见的 lane 偏斜/背压结论在机读侧完全不存在。
        var j_lanes_owned = false;
        var j_lanes: []const LaneDepth = &[_]LaneDepth{};
        if (app_runtime) |content| {
            if (parseLanes(allocator, content)) |ls| {
                j_lanes = ls;
                j_lanes_owned = true;
            } else |_| {}
        }
        defer if (j_lanes_owned) allocator.free(j_lanes);

        const j_caps = common.queryRingCapacities(allocator, sock_path);
        const j_health = judgeHealth(comp_ring, tx_ring, delivery_depth_max, j_caps, true);
        renderRingDepthJson(
            allocator,
            rx_ring,
            tx_ring,
            fill_ring,
            comp_ring,
            mirror_ring,
            free_ring,
            delivery_depth_avg,
            delivery_depth_max,
            j_caps,
            j_lanes,
            j_health,
            queue_opt != null,
            tx_opt != null,
            app_runtime != null,
        ) catch {
            printJsonEnvelope("ring-depth", "{\"error\":\"alloc_failed\"}");
        };
        return;
    }

    var bar_buf: [128]u8 = undefined;
    var b1: [32]u8 = undefined;

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[环形缓冲区深度全景] Ring Buffer Depth Panorama{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (queue_opt == null and tx_opt == null) {
        warnDaemonUnreachable("ring-depth 遥测 (queue/tx)", sock_path);
    }

    // 1. AF_XDP 硬件 UMEM 环（容量来自 daemon，未知则不渲染百分比）
    if (ring_caps.anyKnown()) {
        out.print("  {s}(容量来源: daemon show queue", .{format.ansi(.dim)});
        if (ring_caps.rx) |v| out.print(" RX={d:.0}", .{v});
        if (ring_caps.tx) |v| out.print(" TX={d:.0}", .{v});
        if (ring_caps.fill) |v| out.print(" Fill={d:.0}", .{v});
        if (ring_caps.comp) |v| out.print(" Comp={d:.0}", .{v});
        out.print("){s}\n", .{format.ansi(.reset)});
    } else {
        out.print("  {s}(daemon 未下发环容量：仅显示占用槽位绝对值，不渲染百分比){s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    }

    out.print("{s}[1. AF_XDP UMEM 硬件环 (Kernel <-> Userspace)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  RX Ring (接收环):          {d:<6} 槽位  {s}\n", .{ rx_ring, common.ringBarSuffix(&bar_buf, rx_ring, ring_caps.rx, format.BAR_WIDTH_WIDE) });
    out.print("  TX Ring (发送环):          {d:<6} 槽位  {s}\n", .{ tx_ring, common.ringBarSuffix(&bar_buf, tx_ring, ring_caps.tx, format.BAR_WIDTH_WIDE) });
    out.print("  Fill Ring (填充环):        {d:<6} 槽位  {s}\n", .{ fill_ring, common.ringBarSuffix(&bar_buf, fill_ring, ring_caps.fill, format.BAR_WIDTH_WIDE) });
    out.print("  Completion Ring (完成环):  {d:<6} 槽位  {s}\n", .{ comp_ring, common.ringBarSuffix(&bar_buf, comp_ring, ring_caps.comp, format.BAR_WIDTH_WIDE) });
    out.print("  Mirror Ring (镜像环):      {d:<6} 槽位\n", .{mirror_ring});
    out.print("  Free Ring (复用环):        {d:<6} 槽位\n\n", .{free_ring});

    // 2. SPSC RX 投递队列深度
    out.print("{s}[2. SPSC RX 投递队列深度 (App Worker Ingress)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  平均深度 (Avg):  {d}    峰值深度 (Max): {s}{d}{s}\n\n", .{
        delivery_depth_avg,
        deliveryDepthColor(delivery_depth_max),
        delivery_depth_max,
        format.ansi(.reset),
    });

    // 3. SPSC Lane 分队列深度（解析抽进 parseLanes：JSON 分支复用同一份结论）
    var lanes_owned = false;
    var lanes: []const LaneDepth = &[_]LaneDepth{};
    if (app_runtime) |content| {
        if (parseLanes(allocator, content)) |ls| {
            lanes = ls;
            lanes_owned = true;
        } else |_| {}
    }
    defer if (lanes_owned) allocator.free(lanes);

    if (app_runtime != null) {
        out.print("{s}[3. SPSC Lane 分队列深度 (RSS Queue Steering)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
        if (lanes.len == 0) {
            out.print("  (未找到 SPSC_LANES 数据)\n", .{});
        }
        for (lanes) |ln| {
            const pct: f64 = if (ln.occupancyPct()) |p| p else 0;
            const depth_color = lanePctColor(pct);
            out.print("  Queue {d}: depth={s}{d:<6}{s} max={d:<6} pops={s:<10} {s}\n", .{
                ln.queue,                         depth_color,                                            ln.depth, format.ansi(.reset), ln.max,
                format.formatCount(&b1, ln.pops), format.renderBar(&bar_buf, pct, format.BAR_WIDTH_WIDE),
            });
        }
    } else {
        out.print("{s}[3. SPSC Lane 分队列深度]{s} (无 app-runtime 遥测数据)\n", .{ format.ansi(.bold), format.ansi(.reset) });
    }

    // 4. 背压与健康判定（阈值 = 占 daemon 下发容量的百分比；容量未知时不做百分比判定）
    out.print("\n{s}[4. 背压与健康判定]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}生效阈值（ZLSTACK_CLI_THRESHOLDS 可覆盖）: ring_warn={d:.0}% ring_sat={d:.0}% lane_warn={d:.0}% spsc_delivery_warn={d}{s}\n", .{
        format.ansi(.dim), thresholds.current.ring_warn_pct, thresholds.current.ring_saturation_pct, thresholds.current.lane_warn_pct, thresholds.current.spsc_delivery_warn, format.ansi(.reset),
    });
    // 裁决由 judgeHealth 给出：文本与 JSON 共用同一结论，不再两处各算一遍
    const health = judgeHealth(comp_ring, tx_ring, delivery_depth_max, ring_caps, !(queue_opt == null and tx_opt == null));
    for (health.items()) |p| {
        switch (p) {
            .comp_backlog => {
                if (common.RingCapacities.pct(comp_ring, ring_caps.comp)) |comp_pct| {
                    out.print("  {s}[!] Completion Ring 积压: {d} ({d:.1}% 容量, NIC DMA 回收滞后){s}\n", .{ format.ansi(.yellow), comp_ring, comp_pct, format.ansi(.reset) });
                }
            },
            .tx_high => {
                if (common.RingCapacities.pct(tx_ring, ring_caps.tx)) |tx_pct| {
                    out.print("  {s}[!] TX Ring 水位偏高: {d} ({d:.1}% 容量, 发送引擎饱和){s}\n", .{ format.ansi(.yellow), tx_ring, tx_pct, format.ansi(.reset) });
                }
            },
            .cap_unknown => out.print("  {s}[?] 环容量未知（daemon 未下发）：TX/Completion 水位占比无法判定{s}\n", .{ format.ansi(.dim), format.ansi(.reset) }),
            .delivery_high => out.print("  {s}[!] SPSC 投递队列峰值: {d} (App Worker 处理滞后){s}\n", .{ format.ansi(.yellow), delivery_depth_max, format.ansi(.reset) }),
        }
    }
    if (!health.hasPressure()) {
        if (health.status == .unknown) {
            // fail-closed：数据源不可达时不得把默认零水位渲染成健康
            out.print("  {s}[?] 无法判定：数据源不可达（无环形缓冲/背压遥测）{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
        } else if (ring_caps.anyKnown()) {
            out.print("  {s}[✓ HEALTHY] 全部环形缓冲区水位正常，无背压{s}\n", .{ format.ansi(.green), format.ansi(.reset) });
        }
    }
    out.print("\n", .{});
}

test "ring_depth: parseLanes 区分「没有 lane 数据」与「lane 深度为 0」" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const absent = try parseLanes(allocator, "SPSC_LANES_MISSING=1\n");
    defer allocator.free(absent);
    try testing.expectEqual(@as(usize, 0), absent.len);

    // daemon 实测格式：lane 间 `,`、字段间 `:`，前缀 `q<queue_id>` 是真实 RSS 队列号
    const content = "app=zlwebserver SPSC_LANES=q2:depth=3:max=1024:pops=100,q5:depth=0:max=1024:pops=7 tail\n";
    const lanes = try parseLanes(allocator, content);
    defer allocator.free(lanes);
    try testing.expectEqual(@as(usize, 2), lanes.len);
    try testing.expectEqual(@as(u32, 2), lanes[0].queue);
    try testing.expectEqual(@as(u32, 5), lanes[1].queue);
    try testing.expectEqual(@as(u64, 3), lanes[0].depth);
    try testing.expectEqual(@as(u64, 1024), lanes[0].max);
    try testing.expectEqual(@as(u64, 7), lanes[1].pops);
    // 前缀缺失（旧/异常格式）：回落 lane 序号，而不是丢数据
    const legacy = try parseLanes(allocator, "SPSC_LANES=depth=1:max=2:pops=3,depth=4:max=8:pops=5 \n");
    defer allocator.free(legacy);
    try testing.expectEqual(@as(usize, 2), legacy.len);
    try testing.expectEqual(@as(u32, 0), legacy[0].queue);
    try testing.expectEqual(@as(u32, 1), legacy[1].queue);
    // max=0 时不给百分比（不猜）
    try testing.expectApproxEqAbs(@as(f64, 0.29), lanes[0].occupancyPct().?, 0.01);
    var zero = LaneDepth{ .queue = 9, .depth = 0, .max = 0, .pops = 0 };
    try testing.expectEqual(@as(?f64, null), zero.occupancyPct());
}

test "ring_depth: judgeHealth 与文本分支同一裁决，容量未知不算背压" {
    const testing = std.testing;
    defer thresholds.current = .{};
    const caps = common.RingCapacities{ .rx = 2048, .tx = 2048, .fill = 2048, .comp = 2048 };

    const ok = judgeHealth(0, 0, 0, caps, true);
    try testing.expectEqual(HealthStatus.healthy, ok.status);
    try testing.expect(!ok.hasPressure());

    // tx 打到 80% 容量 → 越过 ring_warn(默认 75%) → pressure，且条目名可机读
    const press = judgeHealth(0, 1638, 0, caps, true);
    try testing.expectEqual(HealthStatus.pressure, press.status);
    try testing.expect(press.hasPressure());
    const items = press.items();
    try testing.expectEqual(Pressure.tx_high, items[items.len - 1]);

    // 容量未知：只报「判定受限」，不得冒充 healthy
    const unknown_caps = common.RingCapacities{};
    const limited = judgeHealth(0, 0, 0, unknown_caps, true);
    try testing.expect(!limited.hasPressure());
    try testing.expectEqual(@as(usize, 1), limited.count);

    // 数据源全不可达：status=unknown（文本与 JSON 都必须走这一支）
    const dead = judgeHealth(0, 0, 0, unknown_caps, false);
    try testing.expectEqual(HealthStatus.unknown, dead.status);
}

test "ring_depth: 判定阈值随 thresholds 覆盖而移动" {
    const testing = std.testing;
    defer thresholds.current = .{};

    // 默认 elevated=64 / warn=256：10 不着色，100 提示（黄），300 背压（红）
    try testing.expectEqualStrings(format.ansi(.dim), deliveryDepthColor(10));
    try testing.expectEqualStrings(format.ansi(.yellow), deliveryDepthColor(100));
    try testing.expectEqualStrings(format.ansi(.red), deliveryDepthColor(300));
    // 覆盖 warn=80 / elevated=40 后，同一个 100 从「提示」升为「告警」
    _ = thresholds.applyOverrides("spsc_delivery_warn=80,spsc_delivery_elevated=40");
    try testing.expectEqualStrings(format.ansi(.red), deliveryDepthColor(100));

    // lane 着色：默认 50/80，覆盖 warn 线到 90 后 60% 不再是黄
    try testing.expectEqualStrings(format.ansi(.yellow), lanePctColor(60.0));
    _ = thresholds.applyOverrides("lane_warn_pct=90");
    try testing.expectEqualStrings(format.ansi(.green), lanePctColor(60.0));
}

test "ring_depth: capacity percentages require daemon capacity" {
    const testing = std.testing;

    try testing.expectApproxEqAbs(@as(f64, 25.0), common.RingCapacities.pct(512, 2048.0).?, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 50.0), common.RingCapacities.pct(2048, 4096.0).?, 0.001);
    // 容量未知：必须返回 null（不得假设容量并输出百分比）
    try testing.expectEqual(@as(?f64, null), common.RingCapacities.pct(512, null));
}
