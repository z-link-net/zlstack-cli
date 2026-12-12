//! 全景综合看板（top）：系统概览、SPSC 队列摘要、延迟摘要表。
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
const readFileAlloc = common.readFileAlloc;
const extractJsonInt = common.extractJsonInt;
const extractJsonFloat = common.extractJsonFloat;
const renderSpscQueueSummary = common.renderSpscQueueSummary;
const queryUdsMulti = common.queryUdsMulti;
const thresholds = @import("../thresholds.zig");
const resolveLatencyFile = @import("latency.zig").resolveLatencyFile;
const HistRow = @import("latency.zig").HistRow;
const collectHistogram = @import("latency.zig").collectHistogram;

// ============================================================================
// 1. 全景综合看板 (top)
// ============================================================================
pub fn renderTop(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool, latency_file: ?[]const u8) !void {
    if (is_json) {
        const all_opt = queryUds(allocator, sock_path, "show all-json");
        defer if (all_opt) |s| allocator.free(s);
        if (all_opt != null) {
            // 直通也要过 jsonSection：daemon 对 `*-json` 的承诺一旦失守（旧版回文本 / 回空），
            // 原样塞进信封会让整份 JSON 无法解析，脚本侧只能拿到半截文档。
            printJsonEnvelope("top", jsonSection(all_opt));
            return;
        }
        // fail-closed：不可达时输出显式错误状态，而非伪空快照
        printJsonUnreachable("top", sock_path);
        return;
    }
    // P0#2: 批量查询 — 将 7 个独立 UDS 连接合并为顺序查询，减少重复探测开销
    const cmds = [_][]const u8{
        "show info",       "show listeners", "show stats",    "show queue", "show batch",
        "show drop",       "show pipeline",  "show capacity", "show tx",    "show stage",
        "show prometheus",
    };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };

    const info_str: []const u8 = if (multi) |m| (m[0] orelse "") else "";
    const listeners_str: []const u8 = if (multi) |m| (m[1] orelse "") else "";
    // 每个源保留可选性：queryUds 返回 null 表示「问不到」，与「测得 0」是两种结论。
    // 旧写法把 null 源当空串再 parseKvInt → 该行的 0 与实测 0 完全同形，看板仍 rc=0。
    const stats_opt: ?[]const u8 = if (multi) |m| m[2] else null;
    const queue_opt: ?[]const u8 = if (multi) |m| m[3] else null;
    const batch_opt: ?[]const u8 = if (multi) |m| m[4] else null;
    const drop_opt: ?[]const u8 = if (multi) |m| m[5] else null;
    const pipe_opt: ?[]const u8 = if (multi) |m| m[6] else null;
    const cap_str: []const u8 = if (multi) |m| (m[7] orelse "") else "";
    const tx_opt: ?[]const u8 = if (multi) |m| m[8] else null;
    const tx_str: []const u8 = tx_opt orelse "";
    const stage_opt: ?[]const u8 = if (multi) |m| m[9] else null;
    // 分位数只有这一个出处：daemon 的 stage-json 是平铺累计计数器，从不包含 p50/p99
    const prom_opt: ?[]const u8 = if (multi) |m| m[10] else null;
    const info_opt_null = multi == null or (multi.?[0] == null);
    const drop_opt_null = drop_opt == null;
    const stage_opt_null = stage_opt == null;

    // 每个读数独占一格缓冲：同一条 print 内复用会被实参求值顺序覆写。
    var na: [12][32]u8 = undefined;

    // 清屏与标题头
    out.print("{s}", .{format.ansi(.clear_screen)});
    out.print("{s}===================================================================================================={s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}zlstack 用户态协议栈实时性能总控全景看板 (Worker Shard & Pipeline Top){s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}===================================================================================================={s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    // ── 分类 1: 全局运行时与内核旁路拓扑 ──
    const backend = format.parseKvString(info_str, "Backend") orelse (if (info_opt_null) "unavailable" else "unknown");
    const workers = format.parseKvInt(info_str, "Workers");
    const shards = format.parseKvInt(info_str, "Shards");

    var addr_str: []const u8 = "*:?(未注册监听)";
    var addr_buf: [64]u8 = undefined;
    if (listeners_str.len > 0) {
        var it = std.mem.tokenizeAny(u8, listeners_str, "\r\n");
        _ = it.next(); // 跳过表头
        if (it.next()) |line| {
            var tok_it = std.mem.tokenizeScalar(u8, line, ' ');
            _ = tok_it.next(); // id 列
            _ = tok_it.next(); // worker 列
            if (tok_it.next()) |port_str| {
                addr_str = std.fmt.bufPrint(&addr_buf, "*:{s}", .{port_str}) catch "*:?";
            }
        }
    }

    out.print("{s}[1. 运行时拓扑与内核旁路架构]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (info_opt_null) {
        warnDaemonUnreachable("show info", sock_path);
    }
    // 实例身份全部来自 daemon `show info`，CLI 不自行断言内核版本/零拷贝模式
    const kernel = format.parseKvString(info_str, "Kernel") orelse "unknown";
    const daemon_pid = format.parseKvIntOpt(info_str, "Pid");
    const zc = format.parseKvString(info_str, "ZeroCopyConfigured");
    const zero_copy_state: []const u8 = if (zc) |v|
        (if (std.mem.eql(u8, v, "true")) "configured" else "disabled")
    else
        "unknown";

    if (workers > 0 or shards > 0) {
        out.print("  后端驱动: {s}{s}{s}   工作线程: {s}{d} Cores ({d} Shards){s}\n", .{
            format.ansi(.green), backend, format.ansi(.reset), format.ansi(.bold), workers, shards, format.ansi(.reset),
        });
        out.print("  物理分流: {s}{d} Queues (RSS Multi-Queue){s}   服务地址: {s}{s}{s}\n", .{
            format.ansi(.bold), if (shards > 0) shards else 4, format.ansi(.reset), format.ansi(.bold), addr_str, format.ansi(.reset),
        });
        if (daemon_pid) |pid| {
            out.print("  实例身份: {s}kernel={s} pid={d} zero_copy={s}{s}\n", .{
                format.ansi(.dim), kernel, pid, zero_copy_state, format.ansi(.reset),
            });
        } else {
            out.print("  实例身份: {s}kernel={s} pid=?(daemon 未下发) zero_copy={s}{s}\n", .{
                format.ansi(.dim), kernel, zero_copy_state, format.ansi(.reset),
            });
        }
    } else {
        out.print("  后端驱动: {s}{s}{s}   连接状态: {s}Daemon Offline or Initializing{s}\n", .{
            format.ansi(.yellow), backend, format.ansi(.reset), format.ansi(.dim), format.ansi(.reset),
        });
    }
    // 跨仓契约身份：daemon 自报版本/schema，不一致时由 CLI 显式标注（不静默按旧口径渲染）
    {
        const daemon_version = format.parseKvString(info_str, "Version") orelse "unpublished";
        const daemon_schema = format.parseKvString(info_str, "MgmtSchema");
        const drift = common.classifySchema(daemon_schema);
        const schema_note: []const u8 = switch (drift) {
            .match => "一致",
            .mismatch => "漂移(字段口径可能已变)",
            .unpublished => "daemon 未声明",
        };
        const schema_color: []const u8 = if (drift == .match) format.ansi(.green) else format.ansi(.yellow);
        out.print("  契约身份: daemon_version={s}{s}{s} mgmt_schema={s}{s}{s} ({s})\n", .{
            format.ansi(.bold), daemon_version,           format.ansi(.reset),
            schema_color,       daemon_schema orelse "-", format.ansi(.reset),
            schema_note,
        });
    }
    // 生产背压：仅在 daemon 明确下发 Pressure 行时展示真实状态
    if (format.parseKvString(info_str, "Pressure")) |pressure| {
        const prod_enabled = kvBoolInTokens(pressure, "production_enabled");
        const bp_enabled = kvBoolInTokens(pressure, "enabled");
        const reason = kvValueInTokens(pressure, "reason") orelse "-";
        out.print("  生产背压: production_enabled={s} enabled={s} reason={s}{s}\n", .{
            boolText(prod_enabled), boolText(bp_enabled), reason, format.ansi(.reset),
        });
    } else if (!info_opt_null) {
        out.print("  生产背压: {s}daemon 未下发 Pressure 状态{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    }
    out.print("\n", .{});

    // ── 分类 2: 物理吞吐与硬件内存环水线 ──
    out.print("{s}[2. 网卡物理吞吐与 AF_XDP 硬件内存环]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    // 三个源各自独立降级：只要有一个问不到，就得在 stdout 上点名（stderr 告警进不了报告）。
    common.printSourcesDegradeNote(&.{ "show stats", "show queue", "show batch" }, &.{ stats_opt != null, queue_opt != null, batch_opt != null });
    out.print("  物理接收: {s:<10} 帧 ({s:<10})   RX Ring水线: {s:<8} (待内核处理槽位)\n", .{
        common.countOrNa(&na[0], stats_opt, "rx_packets"),
        common.bytesOrNa(&na[1], stats_opt, "rx_bytes"),
        common.countOrNa(&na[2], queue_opt, "rx_ring_occupancy"),
    });
    out.print("  物理发送: {s:<10} 帧 ({s:<10})   TX Ring水线: {s:<8} (待网卡DMA槽位)\n", .{
        common.countOrNa(&na[3], stats_opt, "tx_packets"),
        common.bytesOrNa(&na[4], stats_opt, "tx_bytes"),
        common.countOrNa(&na[5], queue_opt, "tx_ring_occupancy"),
    });
    out.print("  填充槽位: {s:<10} 帧 (Fill Ring)    完成槽位:    {s:<8} (Completion Ring)\n", .{
        common.countOrNa(&na[6], queue_opt, "fill_ring_occupancy"),
        common.countOrNa(&na[7], queue_opt, "completion_ring_occupancy"),
    });
    out.print("  自适应批处理: EWMA平均={s}{s}{s} 帧/批 | P95={s}{s}{s} 帧/批 | 峰值批={s}{s}{s} 帧/批\n\n", .{
        format.ansi(.cyan), common.numOrNa(&na[8], batch_opt, "avg_batch"),  format.ansi(.reset),
        format.ansi(.cyan), common.numOrNa(&na[9], batch_opt, "p95_batch"),  format.ansi(.reset),
        format.ansi(.cyan), common.numOrNa(&na[10], batch_opt, "max_batch"), format.ansi(.reset),
    });

    // ── 分类 3: SPSC 共享内存流水线与 RSS 硬件多队列均衡 ──
    out.print("{s}[3. 无锁 SPSC 共享内存流水线与 RSS 物理多队列多核分流均衡]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    common.printSourcesDegradeNote(&.{"show pipeline"}, &.{pipe_opt != null});
    out.print("  SPSC 累计消费: {s}{s}{s} 批次条目   调度轮次: {s}{s}{s} rounds\n", .{
        format.ansi(.bold), common.numOrNa(&na[0], pipe_opt, "execution_typed"),           format.ansi(.reset),
        format.ansi(.dim),  common.numOrNa(&na[1], pipe_opt, "app_runtime_worker_rounds"), format.ansi(.reset),
    });
    // 饥饿违例来自 daemon `show stage` 真实计数器；「源不可达」与「计数器未下发」
    // 都不能被判成「违例为 0」——那是一句会直接误导扩容决策的健康结论。
    const progress_stall: ?u64 = if (stage_opt) |s| format.parseKvIntOpt(s, "protocol_progress_stall") else null;
    const event_starv: ?u64 = if (stage_opt) |s| format.parseKvIntOpt(s, "event_starvation") else null;
    const tx_starv: ?u64 = if (stage_opt) |s| format.parseKvIntOpt(s, "tx_starvation") else null;
    const starv_total: u64 = (progress_stall orelse 0) + (event_starv orelse 0) + (tx_starv orelse 0);
    if (stage_opt_null) {
        out.print("  饥饿违例: {s}[?] 无法判定（show stage 不可达）{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    } else if (progress_stall == null or event_starv == null or tx_starv == null) {
        out.print("  饥饿违例: {s}[?] 违例计数器未完整下发，无法判定是否为零{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    } else if (starv_total == 0) {
        out.print("  饥饿违例: {s}0{s} (progress_stall=0 event=0 tx=0)\n", .{ format.ansi(.green), format.ansi(.reset) });
    } else {
        out.print("  饥饿违例: {s}{d}{s} (progress_stall={d} event={d} tx={d})\n", .{
            format.ansi(.yellow), starv_total, format.ansi(.reset), progress_stall.?, event_starv.?, tx_starv.?,
        });
    }

    // SPSC 队列摘要：daemon UDS `show app-runtime`（不再只读本地文件）
    _ = renderSpscQueueSummary(allocator, sock_path);

    // ── 分类 4: 微秒级端到端延迟画像 ──
    out.print("\n{s}[4. 微秒级端到端协议栈时延画像 (Microsecond Latency Breakdown)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    renderLatencySummaryTable(allocator, prom_opt, latency_file);

    // ── 分类 5: TX 发送引擎与零拷贝模式 ──
    const tx_mode_opt = format.parseKvString(tx_str, "app_tx_mode");
    out.print("\n{s}[5. TX 发送引擎、描述符流转与零拷贝分析]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    common.printSourcesDegradeNote(&.{"show tx"}, &.{tx_opt != null});
    {
        // lend 仲裁摘要：只消费 daemon 真实下发的 lend_* 键。
        // LendArbiter 无 hit/spill 计数 → 「零拷贝命中率」不可计算，此处不渲染该项。
        const lend = common.parseLendTelemetry(tx_str);
        if (!lend.available) {
            out.print("  Lend仲裁: {s}[?] daemon 未下发 lend 遥测（借出池未启用或版本较旧），模式与水位不可用{s}\n", .{
                format.ansi(.dim), format.ansi(.reset),
            });
        } else if (lend.freeRatio()) |fr| {
            const lmc: []const u8 = if (lend.mode == 1) format.ansi(.green) else format.ansi(.yellow);
            out.print("  Lend仲裁: {s}{s}{s}  空闲 {d}/{d} 块 ({d:.1}%)  水线 high={d} low={d}  切换 {d} 次\n", .{
                lmc,       common.lendModeLabel(lend.mode), format.ansi(.reset),
                lend.free, lend.count,                      fr,
                lend.high, lend.low,                        lend.switches,
            });
        } else {
            const lmc: []const u8 = if (lend.mode == 1) format.ansi(.green) else format.ansi(.yellow);
            out.print("  Lend仲裁: {s}{s}{s}  空闲 {d}/{d} 块  水线 high={d} low={d}  切换 {d} 次\n", .{
                lmc,       common.lendModeLabel(lend.mode), format.ansi(.reset),
                lend.free, lend.count,                      lend.high,
                lend.low,  lend.switches,
            });
        }
        // 与 cc-stats 共用同一定义：两个视图对「切换次数」曾给出互相矛盾的结论。
        if (lend.available and lend.switches >= thresholds.current.lend_flapping_switches) {
            out.print("  {s}[!] lend 水位切换 {d} 次（阈值 {d}）：迟滞带可能过窄，零拷贝/拷贝路径频繁抖动{s}\n", .{
                format.ansi(.yellow), lend.switches, thresholds.current.lend_flapping_switches, format.ansi(.reset),
            });
        }
    }
    out.print("  发送模式: {s}{s}{s}   内存拷贝次数: {s}{s}{s}\n", .{
        format.ansi(.green),
        tx_mode_opt orelse "?(daemon 未下发)",
        format.ansi(.reset),
        format.ansi(.bold),
        common.numOrNa(&na[0], tx_opt, "copy_calls"),
        format.ansi(.reset),
    });
    // 零拷贝交付量走 show stats 的 tx_bytes，复制开销走 show tx：两个源各自定性。
    out.print("  零拷贝交付量: {s}              内存复制开销: {s}\n", .{
        common.bytesOrNa(&na[1], stats_opt, "tx_bytes"),
        common.bytesOrNa(&na[2], tx_opt, "copy_bytes"),
    });

    // ── 分类 6: 全链路丢包精确归因诊断 ──
    const drop_total: ?u64 = if (drop_opt) |s| format.parseKvIntOpt(s, "drop_total") else null;
    out.print("\n{s}[6. 全链路丢包精确归因诊断]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    common.printSourcesDegradeNote(&.{"show drop"}, &.{drop_opt != null});
    if (drop_opt_null) {
        // fail-closed：数据源不可达时不得把默认零丢包渲染成健康
        out.print("  健康评估: {s}[?] 无法判定：数据源不可达 (show drop){s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    } else if (drop_total == null) {
        out.print("  健康评估: {s}[?] 无法判定：daemon 未下发 drop_total（不是零丢包）{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    } else if (drop_total.? == 0) {
        out.print("  健康评估: {s}[✓ 全链路零丢包 - HEALTHY]{s} (丢包总数: 0, 丢包率: 0.000%)\n", .{ format.ansi(.green), format.ansi(.reset) });
    } else {
        out.print("  健康评估: {s}[⚠ 检测到丢包 - WARNING]{s} (丢包总数: {d})\n", .{ format.ansi(.yellow), format.ansi(.reset), drop_total.? });
    }
    out.print("  网卡驱动丢包: {s:<6} 协议栈解析丢包: {s:<6} 队列满丢包: {s:<6} 事件队列丢包: {s:<6}\n", .{
        common.numOrNa(&na[0], drop_opt, "rx_drop"),
        common.numOrNa(&na[1], drop_opt, "tx_drop"),
        common.numOrNa(&na[2], drop_opt, "rx_queue_drop"),
        common.numOrNa(&na[3], drop_opt, "event_queue_drop"),
    });

    // ── 分类 7: 动态容量与瓶颈定位 ──
    out.print("\n{s}[7. 系统流水线容量与瓶颈分析]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (cap_str.len == 0) {
        out.print("  {s}[?] 无法判定：show capacity 数据源不可达{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    } else {
        // daemon 响应为多行 key=value：逐行缩进输出（旧实现把整段挤进一行）
        var line_it = std.mem.tokenizeAny(u8, cap_str, "\r\n");
        while (line_it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0) continue;
            out.print("  {s}\n", .{trimmed});
        }
    }
    out.print("----------------------------------------------------------------------------------------------------\n", .{});
}

/// 从 "k=v k2=v2" 形式的行中取指定 key 的值。
fn kvValueInTokens(line: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t");
    while (it.next()) |tok| {
        if (tok.len > key.len and std.mem.startsWith(u8, tok, key) and tok[key.len] == '=') {
            return tok[key.len + 1 ..];
        }
    }
    return null;
}

/// 从 "k=v" 形式的行中取布尔值；缺失或非 true/false 返回 null（未知）。
fn kvBoolInTokens(line: []const u8, key: []const u8) ?bool {
    const v = kvValueInTokens(line, key) orelse return null;
    if (std.mem.eql(u8, v, "true")) return true;
    if (std.mem.eql(u8, v, "false")) return false;
    return null;
}

fn boolText(v: ?bool) []const u8 {
    return if (v) |b| (if (b) "true" else "false") else "unknown";
}

// ── 时延摘要（仅 top 视图）：分位数取 Prometheus 导出，不可得时退到离线快照 ──
fn renderLatencySummaryTable(allocator: std.mem.Allocator, prom_opt: ?[]const u8, latency_file: ?[]const u8) void {
    const latency_path = resolveLatencyFile(latency_file);
    const hist = collectHistogram(prom_opt orelse "");

    if (hist.sampled > 0) {
        out.print("  {s:<18} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}{s}\n", .{
            "STAGE", "COUNT", "AVG", "P50", "P90", "P99", "MAX", format.ansi(.bold),
        });
        out.print("  {s}\n", .{"-" ** 80});
        // top 只摘 4 个能定位瓶颈的关键阶段（其余列看 `zlstack-cli latency`）
        const pick = [_][]const u8{ "handler", "tx_send", "accept", "parse" };
        for (pick) |key| {
            const row = hist.get(key) orelse continue;
            if (!row.hasSamples()) continue;
            printHistSummaryRow(row);
        }
        out.print("  {s}来源: show prometheus 直方图导出；未列出的阶段 = 零样本{s}\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
        return;
    }

    // 实时分位数不可得：先看离线快照能否兜住，兜不住就直说本节无读数
    const file_content = readFileAlloc(allocator, latency_path, 16384);
    defer if (file_content) |c| allocator.free(c);
    if (file_content) |content| {
        out.print("  {s}来源: 离线快照 {s}（show prometheus 未导出直方图）{s}\n", .{
            format.ansi(.dim), latency_path, format.ansi(.reset),
        });
        out.print("  {s:<18} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}{s}\n", .{
            "STAGE", "COUNT", "AVG", "P50", "P90", "P99", "MAX", format.ansi(.bold),
        });
        out.print("  {s}\n", .{"-" ** 80});
        renderStageLatencyLine(content, "handler", "App HTTP Handler");
        renderStageLatencyLine(content, "tx_send", "TX Net Send");
        renderStageLatencyLine(content, "accept", "TCP Accept");
        renderStageLatencyLine(content, "parse", "HTTP Parse");
        return;
    }
    if (prom_opt == null) {
        out.print("  (本节无时延读数：show prometheus 不可达且 {s} 不存在——不是“时延为 0”)\n", .{latency_path});
        return;
    }
    out.print("  (本节无可展分位数：daemon 可达但未导出逐阶段直方图，成因见 `zlstack-cli latency`)\n", .{});
}

/// top 的紧凑行：宽度与上方表头对齐，缺分位数时写 n/a 而不是 0.0 us
fn printHistSummaryRow(row: HistRow) void {
    var b_cnt: [32]u8 = undefined;
    var b_avg: [32]u8 = undefined;
    var b_p50: [32]u8 = undefined;
    var b_p90: [32]u8 = undefined;
    var b_p99: [32]u8 = undefined;
    var b_max: [32]u8 = undefined;

    const cnt_s = if (row.count) |c| format.formatCount(&b_cnt, c) else "n/a";
    out.print("  {s:<18} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}\n", .{
        shortStageLabel(row.label),
        cnt_s,
        usOrNaTop(&b_avg, row.avg),
        usOrNaTop(&b_p50, row.p50),
        usOrNaTop(&b_p90, row.p90),
        usOrNaTop(&b_p99, row.p99),
        usOrNaTop(&b_max, row.max),
    });
}

fn usOrNaTop(dst: []u8, v: ?f64) []const u8 {
    const x = v orelse return "n/a";
    return format.formatUs(dst, x);
}

/// “业务处理 (handler)” → “handler”：top 的列宽容纳不下中文+括号双标签
fn shortStageLabel(label: []const u8) []const u8 {
    const open = std.mem.lastIndexOfScalar(u8, label, '(') orelse return label;
    const close = std.mem.lastIndexOfScalar(u8, label, ')') orelse return label;
    if (close <= open + 1) return label;
    return label[open + 1 .. close];
}

fn renderStageLatencyLine(json_text: []const u8, key: []const u8, display_name: []const u8) void {
    var search_buf: [64]u8 = undefined;
    if (key.len + 3 > search_buf.len) return;
    const search = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return;

    const pos = std.mem.indexOf(u8, json_text, search) orelse return;
    const sub = json_text[pos + search.len ..];
    const brace_end = std.mem.indexOfScalar(u8, sub, '}') orelse return;
    const item = sub[0..brace_end];

    const cnt = extractJsonInt(item, "count");
    if (cnt == 0) return;

    const avg = extractJsonFloat(item, "avg");
    const p50 = extractJsonFloat(item, "p50");
    const p90 = extractJsonFloat(item, "p90");
    const p99 = extractJsonFloat(item, "p99");
    const max = extractJsonFloat(item, "max");

    var b_cnt: [32]u8 = undefined;
    var b_avg: [32]u8 = undefined;
    var b_p50: [32]u8 = undefined;
    var b_p90: [32]u8 = undefined;
    var b_p99: [32]u8 = undefined;
    var b_max: [32]u8 = undefined;

    out.print("  {s:<18} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}\n", .{
        display_name,
        format.formatCount(&b_cnt, cnt),
        format.formatUs(&b_avg, avg),
        format.formatUs(&b_p50, p50),
        format.formatUs(&b_p90, p90),
        format.formatUs(&b_p99, p99),
        format.formatUs(&b_max, max),
    });
}

test "top: renderStageLatencyLine stack parsing" {
    const testing = std.testing;
    const sample = "{\"handler\":{\"count\":100,\"avg\":12.5,\"p50\":10.0,\"p90\":15.0,\"p99\":25.0,\"max\":50.0}}";
    try testing.expectEqual(@as(u64, 100), extractJsonInt(sample, "count"));
    try testing.expectApproxEqAbs(@as(f64, 12.5), extractJsonFloat(sample, "avg"), 0.001);
}
