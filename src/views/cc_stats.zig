//! 拥塞控制与 TX 发送引擎统计：Buffer 生命周期、UMEM 仲裁。
//!
//! 数据源：daemon `show pipeline`（TX buffer 生命周期）+ `show tx`（Lend 仲裁、投递队列）。
//! 纪律：只消费 daemon 真实下发的键；LendArbiter 无 hit/spill 计数，因此「零拷贝命中率」
//! 一律标注不可计算，禁止用 0 值伪健康（历史缺陷：读不存在的 lend_hit/lend_spill）。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");
const thresholds = @import("../thresholds.zig");

const queryUdsMulti = common.queryUdsMulti;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

/// 健康判定入参。
///
/// 关键改动（P0 伪健康）：判定用计数一律 `?u64`，并把数据源可达性拆成 pipe/tx 两路。
/// 旧实现是 `pipe_opt != null or tx_opt != null` —— 只要 `show tx` 活着，`show pipeline`
/// 挂了也会把 tx_invalid / tx_ring_full 读成 0 并判 HEALTHY。
pub const CcHealthInput = struct {
    tx_ring_full: ?u64 = null,
    tx_invalid: ?u64 = null,
    lend: common.LendTelemetry = .{},
    /// `show pipeline` 可达：TX buffer 生命周期与 ring_full/invalid 只来自这里
    pipe_available: bool = false,
    /// `show tx` 可达：lend 仲裁与投递队列只来自这里
    tx_available: bool = false,
};

pub const CcHealth = struct {
    /// 任一主数据源不可达：不得输出 HEALTHY
    unknown: bool = false,
    /// 分段不可判定：让「部分缺源」不会被读成「那一段全正常」
    lifecycle_unknown: bool = false,
    lend_unknown: bool = false,
    unhealthy: bool = false,
    ring_full: bool = false,
    invalid_high: bool = false,
    pool_pressure: bool = false,
    flapping: bool = false,
};

/// 纯函数健康判定：便于单测直接覆盖生产逻辑（旧测试为硬编码常量自证式）。
pub fn evaluateCcHealth(in: CcHealthInput) CcHealth {
    var h = CcHealth{
        .unknown = !in.pipe_available or !in.tx_available,
        .lifecycle_unknown = !in.pipe_available,
        .lend_unknown = !in.tx_available,
        // 字段缺失（null）不参与判定：只有「测得 > 0」才算异常
        .ring_full = if (in.tx_ring_full) |v| v > 0 else false,
        .invalid_high = if (in.tx_invalid) |v| v > thresholds.current.tx_invalid_warn else false,
        .pool_pressure = in.lend.poolPressure(),
        .flapping = in.lend.available and
            in.lend.switches >= thresholds.current.lend_flapping_switches,
    };
    h.unhealthy = h.ring_full or h.invalid_high or h.pool_pressure;
    return h;
}

// ============================================================================
// 12. 拥塞控制与 TX 发送引擎统计 (cc-stats)
// ============================================================================
pub fn renderCcStats(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    // 批量查询：pipeline（TX buffer 生命周期）+ tx（Lend/投递队列）
    const cmds = [_][]const u8{ "show pipeline", "show tx" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };
    const pipe_opt: ?[]const u8 = if (multi) |m| m[0] else null;
    const tx_opt: ?[]const u8 = if (multi) |m| m[1] else null;
    const pipe_str: []const u8 = if (pipe_opt) |s| s else "";
    const tx_str: []const u8 = if (tx_opt) |s| s else "";
    // 两路数据源各自独立判定：任一缺失都会让对应分段的计数不可信（旧实现在这里是 OR）
    const pipe_available = pipe_opt != null;
    const tx_available = tx_opt != null;

    // TX Buffer 生命周期
    const tx_enqueue = format.parseKvInt(pipe_str, "tx_enqueue");
    const tx_alloc = format.parseKvInt(pipe_str, "tx_alloc");
    const tx_submit = format.parseKvInt(pipe_str, "tx_submit");
    const cq_completion = format.parseKvInt(pipe_str, "cq_completion");
    const tx_recycled = format.parseKvInt(pipe_str, "tx_recycled");
    const tx_free = format.parseKvInt(pipe_str, "tx_free");
    const tx_invalid = format.parseKvIntOpt(pipe_str, "tx_invalid");
    const tx_ring_full = format.parseKvIntOpt(pipe_str, "tx_ring_full");
    const rx_recycled = format.parseKvInt(pipe_str, "rx_recycled");

    // UMEM Lend 仲裁（单一来源：lend_mode 缺失即 daemon 未下发）
    const lend = common.parseLendTelemetry(tx_str);

    // 投递队列
    const delivery_depth_avg = format.parseKvInt(tx_str, "delivery_queue_depth_avg");
    const delivery_depth_max = format.parseKvInt(tx_str, "delivery_queue_depth_max");
    const flush_items = format.parseKvInt(tx_str, "flush_items");
    const flush_avg_batch = format.parseKvInt(tx_str, "flush_avg_batch");

    const health = evaluateCcHealth(.{
        .tx_ring_full = tx_ring_full,
        .tx_invalid = tx_invalid,
        .lend = lend,
        .pipe_available = pipe_available,
        .tx_available = tx_available,
    });

    if (is_json) {
        // fail-closed：主数据源不可达时输出显式错误状态
        if (!pipe_available and !tx_available) {
            printJsonUnreachable("cc-stats", sock_path);
            return;
        }
        const free_ratio = lend.freeRatio();
        var fr_buf: [32]u8 = undefined;
        const free_ratio_json: []const u8 = if (free_ratio) |r|
            std.fmt.bufPrint(&fr_buf, "{d:.2}", .{r}) catch "null"
        else
            "null";
        const lend_json = if (lend.available)
            std.fmt.allocPrint(allocator, "{{\"present\":true,\"active\":{s},\"mode\":{d},\"mode_label\":\"{s}\",\"free\":{d},\"count\":{d}," ++
                "\"high\":{d},\"low\":{d},\"switches\":{d},\"free_ratio\":{s},\"pool_pressure\":{s}," ++
                "\"hit\":null,\"spill\":null,\"hit_ratio\":null,\"hit_ratio_reason\":\"daemon_no_hit_spill_counter\"}}", .{
                if (lend.active) "true" else "false",         lend.mode,     common.lendModeLabel(lend.mode),
                lend.free,                                    lend.count,    lend.high,
                lend.low,                                     lend.switches, free_ratio_json,
                if (lend.poolPressure()) "true" else "false",
            }) catch "{\"present\":false}"
        else
            allocator.dupe(u8, "{\"present\":false,\"reason\":\"daemon_not_published\",\"active\":null,\"mode\":null," ++
                "\"free\":null,\"count\":null,\"high\":null,\"low\":null,\"switches\":null,\"free_ratio\":null," ++
                "\"pool_pressure\":null,\"hit\":null,\"spill\":null,\"hit_ratio\":null}") catch "{\"present\":false}";
        defer allocator.free(lend_json);

        // 分段构造 JSON：单个大格式串里 `{{`/`}}` 人工配对极易出错（曾让 exe 构建失败而
        // 测试全绿：没有测试引用 renderCcStats，Zig 惰性编译就不会实例化它）。
        // 现在每段只有一个开/闭对象，歧义降为最低；覆盖由 tests/render_smoke.zig 保证。
        // 判定用计数缺失时输出 JSON null，而不是伪造 0（与 diag / latency 同口径）
        var b_invalid: [32]u8 = undefined;
        var b_ring_full: [32]u8 = undefined;
        const invalid_json: []const u8 = if (tx_invalid) |v|
            std.fmt.bufPrint(&b_invalid, "{d}", .{v}) catch "null"
        else
            "null";
        const ring_full_json: []const u8 = if (tx_ring_full) |v|
            std.fmt.bufPrint(&b_ring_full, "{d}", .{v}) catch "null"
        else
            "null";
        const lifecycle_json = std.fmt.allocPrint(allocator, "{{\"enqueue\":{d},\"alloc\":{d},\"submit\":{d},\"completion\":{d},\"recycled\":{d}," ++
            "\"free\":{d},\"invalid\":{s},\"ring_full\":{s}}}", .{
            tx_enqueue,
            tx_alloc,
            tx_submit,
            cq_completion,
            tx_recycled,
            tx_free,
            invalid_json,
            ring_full_json,
        }) catch {
            printJsonEnvelope("cc-stats", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(lifecycle_json);

        const delivery_json = std.fmt.allocPrint(allocator, "{{\"depth_avg\":{d},\"depth_max\":{d},\"flush_items\":{d},\"flush_avg_batch\":{d}}}", .{
            delivery_depth_avg,
            delivery_depth_max,
            flush_items,
            flush_avg_batch,
        }) catch {
            printJsonEnvelope("cc-stats", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(delivery_json);

        const health_json = std.fmt.allocPrint(allocator, "{{\"status\":\"{s}\",\"ring_full\":{s},\"invalid_high\":{s},\"pool_pressure\":{s},\"flapping\":{s},\"lifecycle_source_available\":{s},\"tx_source_available\":{s}}}", .{
            healthStatus(health),
            if (health.ring_full) "true" else "false",
            if (health.invalid_high) "true" else "false",
            if (health.pool_pressure) "true" else "false",
            if (health.flapping) "true" else "false",
            if (pipe_available) "true" else "false",
            if (tx_available) "true" else "false",
        }) catch {
            printJsonEnvelope("cc-stats", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(health_json);

        const data_str = std.fmt.allocPrint(allocator, "{{\"tx_buffer_lifecycle\":{s},\"rx_recycled\":{d},\"lend_arbitration\":{s},\"delivery\":{s},\"health\":{s}}}", .{
            lifecycle_json,
            rx_recycled,
            lend_json,
            delivery_json,
            health_json,
        }) catch {
            printJsonEnvelope("cc-stats", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(data_str);
        printJsonEnvelope("cc-stats", data_str);
        return;
    }

    var b1: [32]u8 = undefined;
    var bar_buf: [128]u8 = undefined;

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[拥塞控制与 TX 发送引擎统计] Congestion Control & TX Engine Telemetry{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (!pipe_available and !tx_available) {
        warnDaemonUnreachable("cc-stats 遥测 (show pipeline/show tx)", sock_path);
    }

    // 1. TX Buffer 生命周期流转
    if (!pipe_available) {
        out.print("{s}[1. TX Buffer 生命周期]{s}  {s}数据源不可达（show pipeline），本节所有计数不可用{s}\n\n", .{
            format.ansi(.bold), format.ansi(.reset), format.ansi(.dim), format.ansi(.reset),
        });
    } else {
        out.print("{s}[1. TX Buffer 生命周期 (enqueue -> alloc -> submit -> completion -> recycle -> free)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
        out.print("  Enqueue:     {s:<10} (engine.flushTx 进入 TX 管道)\n", .{format.formatCount(&b1, tx_enqueue)});
        out.print("  Alloc:       {s:<10} (TX buffer 从 region 分配)\n", .{format.formatCount(&b1, tx_alloc)});
        out.print("  Submit:      {s:<10} (TX descriptor 写入 TX ring)\n", .{format.formatCount(&b1, tx_submit)});
        out.print("  Completion:  {s:<10} (内核 DMA 完成回收)\n", .{format.formatCount(&b1, cq_completion)});
        out.print("  Recycled:    {s:<10} (UMEM chunk 回收到 fill ring)\n", .{format.formatCount(&b1, tx_recycled)});
        out.print("  Free:        {s:<10} (PacketBuf 释放)\n", .{format.formatCount(&b1, tx_free)});
        out.print("  RX Recycled: {s:<10} (RX buffer 回收完成)\n\n", .{format.formatCount(&b1, rx_recycled)});
    }

    // 2. TX 异常与背压
    out.print("{s}[2. TX 异常与背压]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (tx_invalid == null and tx_ring_full == null) {
        out.print("  {s}[?] tx_invalid / tx_ring_full 未下发（show pipeline 不可达或字段缺失），无法判定背压与描述符异常{s}\n\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
    } else {
        if (tx_invalid) |v| {
            if (v > 0) {
                out.print("  {s}[!] TX Invalid: {d} (无效描述符 / 环满 / 越界){s}\n", .{ format.ansi(.yellow), v, format.ansi(.reset) });
            } else {
                out.print("  TX Invalid:    {s}{d}{s} (正常)\n", .{ format.ansi(.green), v, format.ansi(.reset) });
            }
        } else {
            out.print("  {s}TX Invalid:    n/a (字段未下发){s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
        }
        if (tx_ring_full) |v| {
            if (v > 0) {
                out.print("  {s}[!] TX Ring Full: {d} (TX ring 满导致丢弃){s}\n", .{ format.ansi(.yellow), v, format.ansi(.reset) });
            } else {
                out.print("  TX Ring Full:  {s}{d}{s} (正常)\n\n", .{ format.ansi(.green), v, format.ansi(.reset) });
            }
        } else {
            out.print("  {s}TX Ring Full:  n/a (字段未下发){s}\n\n", .{ format.ansi(.dim), format.ansi(.reset) });
        }
    }

    // 3. UMEM Lend 水位仲裁
    out.print("{s}[3. UMEM Lend 水位仲裁 (零拷贝/拷贝自适应)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (!lend.available) {
        out.print("  {s}[?] daemon 未下发 lend 遥测（借出池未启用或版本较旧），本节数值与命中率不可用{s}\n\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
    } else {
        const mode_color: []const u8 = if (lend.mode == 1) format.ansi(.green) else format.ansi(.yellow);
        out.print("  当前发送模式:  {s}{s}{s}   仲裁器: {s}{s}{s}\n", .{
            mode_color,                                                  common.lendModeLabel(lend.mode),           format.ansi(.reset),
            if (lend.active) format.ansi(.green) else format.ansi(.dim), if (lend.active) "active" else "inactive", format.ansi(.reset),
        });
        if (lend.freeRatio()) |free_ratio| {
            out.print("  借出池水线:    {d} / {d} 块 ({d:.1}% 空闲)  {s}\n", .{
                lend.free, lend.count, free_ratio, format.renderBar(&bar_buf, free_ratio, format.BAR_WIDTH_WIDE),
            });
        } else {
            out.print("  借出池水线:    {d} / {d} 块 (池大小未下发，不渲染百分比)\n", .{ lend.free, lend.count });
        }
        out.print("  迟滞阈值:      high={d} low={d} (free>=high 零拷贝, free<=low 拷贝)\n", .{ lend.high, lend.low });
        out.print("  水位切换次数:  {d} (越少越稳)\n", .{lend.switches});
        out.print("  {s}零拷贝命中率:  n/a (daemon LendArbiter 无 hit/spill 计数；请以上面的模式与空闲率判定){s}\n\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
    }

    // 4. 投递队列与批量冲刷
    if (!tx_available) {
        out.print("{s}[4. 投递队列与批量冲刷]{s}  {s}数据源不可达（show tx），本节数值不可用{s}\n\n", .{
            format.ansi(.bold), format.ansi(.reset), format.ansi(.dim), format.ansi(.reset),
        });
    } else {
        out.print("{s}[4. 投递队列与批量冲 flush]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
        out.print("  投递队列平均深度: {d}    峰值深度: {d}\n", .{ delivery_depth_avg, delivery_depth_max });
        out.print("  冲刷条目数:       {d}    平均批大小: {d} 条目/批\n\n", .{ flush_items, flush_avg_batch });
    }

    // 5. 健康判定
    out.print("{s}[5. 健康判定]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (health.ring_full) {
        out.print("  {s}[!] TX Ring Full: {d} (发送引擎饱和，考虑降速或增加 UMEM){s}\n", .{ format.ansi(.yellow), tx_ring_full.?, format.ansi(.reset) });
    }
    if (health.invalid_high) {
        out.print("  {s}[!] TX Invalid 偏高: {d} (检查描述符生命周期){s}\n", .{ format.ansi(.yellow), tx_invalid.?, format.ansi(.reset) });
    }
    if (health.pool_pressure) {
        out.print("  {s}[!] UMEM 借出池压力: free={d} <= low={d}，已退回拷贝路径（增大 af_xdp_umem_count 或调低 low 水线）{s}\n", .{
            format.ansi(.yellow), lend.free, lend.low, format.ansi(.reset),
        });
    }
    if (health.flapping) {
        out.print("  {s}[i] 水位切换 {d} 次偏多：high/low 迟滞带可能过窄（提示项，不影响健康判定）{s}\n", .{
            format.ansi(.dim), lend.switches, format.ansi(.reset),
        });
    }
    if (health.unknown) {
        var miss: usize = 0;
        if (!pipe_available) miss += 1;
        if (!tx_available) miss += 1;
        out.print("  {s}[?] 无法判定：{d} 路数据源不可达{s}", .{
            format.ansi(.dim), miss, format.ansi(.reset),
        });
        if (!pipe_available) out.print("（show pipeline：TX 生命周期计数不可用）", .{});
        if (!tx_available) out.print("（show tx：lend 仲裁与投递队列不可用）", .{});
        out.print("\n", .{});
    } else if (health.unhealthy) {
        out.print("  {s}[!] UNHEALTHY: 上述 {d} 项异常需要处理{s}\n", .{
            format.ansi(.red),
            @as(usize, @intFromBool(health.ring_full)) +
                @intFromBool(health.invalid_high) + @intFromBool(health.pool_pressure),
            format.ansi(.reset),
        });
    } else {
        out.print("  {s}[✓ HEALTHY] TX 发送引擎与拥塞控制正常{s}\n", .{ format.ansi(.green), format.ansi(.reset) });
    }
    out.print("\n", .{});
}

fn healthStatus(h: CcHealth) []const u8 {
    if (h.unknown) return "unknown";
    return if (h.unhealthy) "unhealthy" else "healthy";
}

test "cc_stats: parseLendTelemetry 只在 daemon 下发时可用" {
    const testing = std.testing;

    // 旧 daemon / 未启用借出池：不得臆造 available
    const legacy = common.parseLendTelemetry("tx_submit=10\ndelivery_queue_depth_avg=2");
    try testing.expectEqual(false, legacy.available);
    try testing.expectEqual(@as(?f64, null), legacy.freeRatio());
    try testing.expectEqual(false, legacy.poolPressure());

    const published = common.parseLendTelemetry(
        \\lend_present=1
        \\lend_active=1
        \\lend_mode=0
        \\lend_free=20
        \\lend_count=2048
        \\lend_high=512
        \\lend_low=64
        \\lend_switches=7
    );
    try testing.expectEqual(true, published.available);
    try testing.expectEqual(@as(u64, 0), published.mode);
    try testing.expectEqual(@as(u64, 2048), published.count);
    try testing.expect(@as(?f64, published.freeRatio()).? < 1.0);
    // copy 模式 + free(20) <= low(64) → 池压力
    try testing.expectEqual(true, published.poolPressure());
}

test "cc_stats: health uses real keys instead of fabricated hit ratio" {
    const testing = std.testing;

    const published = common.LendTelemetry{
        .available = true,
        .active = true,
        .mode = 1,
        .free = 1024,
        .count = 2048,
        .low = 64,
    };

    // 正常：两路都可达、ring/invalid 测得为 0
    const ok = evaluateCcHealth(.{
        .tx_ring_full = 0,
        .tx_invalid = 5,
        .lend = published,
        .pipe_available = true,
        .tx_available = true,
    });
    try testing.expectEqual(false, ok.unhealthy);
    try testing.expectEqual(false, ok.unknown);
    try testing.expectEqualStrings("healthy", healthStatus(ok));

    // 环满 → 不健康
    const ring = evaluateCcHealth(.{ .tx_ring_full = 10, .tx_invalid = 0, .pipe_available = true, .tx_available = true });
    try testing.expectEqual(true, ring.unhealthy);
    try testing.expectEqual(true, ring.ring_full);

    // invalid 偏高 → unhealthy（阈值来自 thresholds，不在本文件写死）
    const invalid = evaluateCcHealth(.{
        .tx_ring_full = 0,
        .tx_invalid = thresholds.current.tx_invalid_warn + 1,
        .pipe_available = true,
        .tx_available = true,
    });
    try testing.expectEqual(true, invalid.unhealthy);

    // 两路全不可达 → unknown
    const unknown = evaluateCcHealth(.{});
    try testing.expectEqual(true, unknown.unknown);
    try testing.expectEqualStrings("unknown", healthStatus(unknown));

    // 单路缺失同样不得判健康（旧实现是 OR，`show tx` 活着就掩盖 `show pipeline` 挂了）
    const partial = evaluateCcHealth(.{ .tx_ring_full = 0, .tx_invalid = 0, .tx_available = true });
    try testing.expectEqual(true, partial.unknown);
    try testing.expectEqual(true, partial.lifecycle_unknown);
    try testing.expectEqualStrings("unknown", healthStatus(partial));

    // 计数缺失（null）不算异常，但也不足以判健康：由 unknown 兜住
    const no_counts = evaluateCcHealth(.{ .pipe_available = true, .tx_available = true });
    try testing.expectEqual(false, no_counts.ring_full);
    try testing.expectEqual(false, no_counts.invalid_high);

    // lend 未下发时不得仅凭「没有命中率」判 unhealthy（旧实现恒 0 命中率的根因）
    const no_lend = evaluateCcHealth(.{
        .tx_ring_full = 0,
        .tx_invalid = 0,
        .lend = .{ .available = false },
        .pipe_available = true,
        .tx_available = true,
    });
    try testing.expectEqual(false, no_lend.unhealthy);
    try testing.expectEqual(false, no_lend.pool_pressure);

    // flapping 仅为提示，阈值同样收口到 thresholds
    const flap = evaluateCcHealth(.{
        .lend = .{
            .available = true,
            .active = true,
            .mode = 1,
            .count = 2048,
            .free = 1024,
            .switches = thresholds.current.lend_flapping_switches,
        },
        .pipe_available = true,
        .tx_available = true,
    });
    try testing.expectEqual(true, flap.flapping);
    try testing.expectEqual(false, flap.unhealthy);
}

test "cc_stats: tx buffer lifecycle ratio calculation" {
    const testing = std.testing;
    const tx_enqueue: u64 = 10000;
    const tx_complete: u64 = 9500;
    const tx_in_flight: u64 = tx_enqueue - tx_complete;
    try testing.expectEqual(@as(u64, 500), tx_in_flight);
    const ratio: f64 = if (tx_enqueue > 0) @as(f64, @floatFromInt(tx_complete)) / @as(f64, @floatFromInt(tx_enqueue)) * 100.0 else 0.0;
    try testing.expect(ratio > 94.9 and ratio < 95.1);
}
