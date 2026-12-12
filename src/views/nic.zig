//! NIC 状态视图：网卡队列、XDP 统计、RSS 分布。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const queryUdsMulti = common.queryUdsMulti;
const queryRingCapacities = common.queryRingCapacities;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

/// 占用率；容量未知（daemon 未下发）时返回 null，调用方不得渲染百分比。
pub fn calcRingPct(occupancy: u64, capacity: ?f64) ?f64 {
    return common.RingCapacities.pct(occupancy, capacity);
}

/// 环占用行后缀：已知容量→百分比条；未知→显式标注，绝不伪造百分比。
fn ringSuffix(buf: []u8, occupancy: u64, capacity: ?f64) []const u8 {
    return common.ringBarSuffix(buf, occupancy, capacity, format.BAR_WIDTH_WIDE);
}

// ============================================================================
// 2. 数据面流量与硬件网卡 Ring 水线 (flow / nic)
// ============================================================================
/// 计数字段渲染：数据源不可达输出 `n/a`，可达时与旧实现逐字节一致。
/// 「问不到」绝不能显示成 0——0 会被读成「零丢包 / 零错误」这类反向结论。
fn intOrNa(buf: []u8, src: ?[]const u8, key: []const u8) []const u8 {
    const s = src orelse return "n/a";
    return std.fmt.bufPrint(buf, "{d}", .{format.parseKvInt(s, key)}) catch "n/a";
}

/// 吞吐字段渲染（沿用 formatCount/formatBytes 的量级缩写）。
fn qtyOrNa(buf: []u8, src: ?[]const u8, key: []const u8, bytes: bool) []const u8 {
    const s = src orelse return "n/a";
    const v = format.parseKvInt(s, key);
    return if (bytes) format.formatBytes(buf, v) else format.formatCount(buf, v);
}

pub fn renderNic(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    if (is_json) {
        // P1-1: JSON 模式也使用 queryUdsMulti 批量查询，与非 JSON 模式一致
        const cmds = [_][]const u8{ "show flow-json", "show queue-json", "show batch-json", "show wakeup-json" };
        const multi = queryUdsMulti(allocator, sock_path, &cmds);
        defer if (multi) |m| {
            for (m) |opt| if (opt) |s| allocator.free(s);
            allocator.free(m);
        };
        const flow_opt: ?[]const u8 = if (multi) |m| m[0] else null;
        const queue_opt: ?[]const u8 = if (multi) |m| m[1] else null;
        const batch_opt: ?[]const u8 = if (multi) |m| m[2] else null;
        const wakeup_opt: ?[]const u8 = if (multi) |m| m[3] else null;

        // fail-closed：全部查询失败时输出显式错误状态
        if (flow_opt == null and queue_opt == null and batch_opt == null and wakeup_opt == null) {
            printJsonUnreachable("nic", sock_path);
            return;
        }

        // JSON 组文档走堆分配：避免固定 1024 字节缓冲静默截断（P1-3）
        // 各子段必须经 jsonSection 校验：daemon 对 `*-json` 的承诺一旦失守（旧版回文本、
        // 半写留残片），原样拼接会让整份输出变成非法 JSON，把单个子段的故障放大成整条命令。
        //
        // 失效源口径：JSON 的 unavailable_sources 用 data 的字段名（flow/queue/batch/wakeup），
        // 让机器消费方能直接把它和 `data.<字段> == null` 对齐；文本模式用 daemon 命令名，
        // 因为人拿到名字后的下一步是去复现那条查询。两种模式各按各自读者的口径，不是笔误。
        var src_buf: [128]u8 = undefined;
        const unavail = common.unavailableJsonInto(&src_buf, &.{ "flow", "queue", "batch", "wakeup" }, &.{
            flow_opt != null, queue_opt != null, batch_opt != null, wakeup_opt != null,
        });
        const data_str = std.fmt.allocPrint(allocator, "{{\"flow\":{s},\"queue\":{s},\"batch\":{s},\"wakeup\":{s},\"unavailable_sources\":[{s}]}}", .{
            common.jsonSection(flow_opt),
            common.jsonSection(queue_opt),
            common.jsonSection(batch_opt),
            common.jsonSection(wakeup_opt),
            unavail,
        }) catch {
            printJsonEnvelope("nic", "{\"error\":\"json_alloc_failed\"}");
            return;
        };
        defer allocator.free(data_str);
        printJsonEnvelope("nic", data_str);
        return;
    }
    // P2#11: 批量查询 — 将 4 个独立 UDS 连接合并为 queryUdsMulti 批量查询
    // show drop 提供真实网卡/协议栈丢包计数，避免硬编码「网卡丢包: 0」
    const cmds = [_][]const u8{ "show stats", "show queue", "show batch", "show wakeup", "show drop" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };

    const queue_str: []const u8 = if (multi) |m| (m[1] orelse "") else "";
    const drop_str: []const u8 = if (multi) |m| (m[4] orelse "") else "";
    const stats_opt: ?[]const u8 = if (multi) |m| m[0] else null;
    const queue_opt: ?[]const u8 = if (multi) |m| m[1] else null;
    const batch_opt: ?[]const u8 = if (multi) |m| m[2] else null;
    const wakeup_opt: ?[]const u8 = if (multi) |m| m[3] else null;
    const drop_opt: ?[]const u8 = if (multi) |m| m[4] else null;

    var bar_buf: [128]u8 = undefined;

    // 每个字段一块缓冲：同一条 print 里复用同一 buffer 会让参数互相覆盖（渲染别名事故）
    var na: [12][32]u8 = undefined;

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[网卡物理层与硬件环水线] NIC Hardware IO & AF_XDP Ring Telemetry{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (stats_opt == null and queue_opt == null and batch_opt == null and wakeup_opt == null) {
        warnDaemonUnreachable("nic 遥测 (stats/queue/batch/wakeup)", sock_path);
    }

    // 单源失败也要显式：旧实现只在「全失败」时告警，部分失败表现为一串 0，
    // 读起来像「一切正常」，而这正是最需要被看见的降级。
    var unavail_buf: [160]u8 = undefined;
    const unavail_txt = common.unavailableInto(&unavail_buf, &.{ "show stats", "show queue", "show batch", "show wakeup", "show drop" }, &.{
        stats_opt != null, queue_opt != null, batch_opt != null, wakeup_opt != null, drop_opt != null,
    });
    if (unavail_txt.len > 0) {
        out.print("  {s}[数据源] 不可达: {s} —— 对应字段显示 n/a（不是 0）{s}\n\n", .{ format.ansi(.yellow), unavail_txt, format.ansi(.reset) });
    }

    out.print("【1. 物理网卡端口收发吞吐 (Physical Ingress / Egress)】\n", .{});
    out.print("  → 物理接收 (RX): {s:<12} 报文  |  {s:<12}  |  错误计数: {s}\n", .{
        qtyOrNa(&na[0], stats_opt, "rx_packets", false), qtyOrNa(&na[1], stats_opt, "rx_bytes", true), intOrNa(&na[2], stats_opt, "errors"),
    });
    const rx_drop = format.parseKvInt(drop_str, "rx_drop");
    const rq_drop = format.parseKvInt(drop_str, "rx_queue_drop");
    var drop_buf: [64]u8 = undefined;
    const drop_txt: []const u8 = if (drop_opt == null)
        "N/A（show drop 不可达）"
    else
        std.fmt.bufPrint(&drop_buf, "{d} (队列满 {d})", .{ rx_drop, rq_drop }) catch "N/A";
    out.print("  → 物理发送 (TX): {s:<12} 报文  |  {s:<12}  |  网卡驱动丢包: {s}\n\n", .{
        qtyOrNa(&na[3], stats_opt, "tx_packets", false), qtyOrNa(&na[4], stats_opt, "tx_bytes", true), drop_txt,
    });

    out.print("【2. AF_XDP UMEM 内存环实时槽位水线 (Ring Occupancy)】\n", .{});
    if (queue_opt == null) {
        out.print("  {s}[✗] show queue 数据源不可达：以下槽位读数 0 是占位值，不代表真实水位{s}\n", .{ format.ansi(.red), format.ansi(.reset) });
    }
    // 环容量只信 daemon `show queue` 下发值；取不到就不渲染百分比（fail-closed）
    const ring_caps = queryRingCapacities(allocator, sock_path);
    if (ring_caps.anyKnown()) {
        out.print("  {s}(容量来源: daemon show queue 实时下发", .{format.ansi(.dim)});
        if (ring_caps.rx) |v| out.print(" RX={d:.0}", .{v});
        if (ring_caps.tx) |v| out.print(" TX={d:.0}", .{v});
        if (ring_caps.fill) |v| out.print(" Fill={d:.0}", .{v});
        if (ring_caps.comp) |v| out.print(" Comp={d:.0}", .{v});
        out.print("){s}\n", .{format.ansi(.reset)});
    } else {
        out.print("  {s}(daemon 未下发环容量：仅显示占用槽位绝对值，不渲染百分比){s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    }
    const rx_ring = format.parseKvInt(queue_str, "rx_ring_occupancy");
    const tx_ring = format.parseKvInt(queue_str, "tx_ring_occupancy");
    const fill_ring = format.parseKvInt(queue_str, "fill_ring_occupancy");
    const comp_ring = format.parseKvInt(queue_str, "completion_ring_occupancy");
    const mirror_ring = format.parseKvInt(queue_str, "mirror_ring_occupancy");
    const free_ring = format.parseKvInt(queue_str, "free_ring_occupancy");

    out.print("  → RX Ring (接收报文环):       {d:<6} 槽位  {s}\n", .{ rx_ring, ringSuffix(&bar_buf, rx_ring, ring_caps.rx) });
    out.print("  → TX Ring (发送排队环):       {d:<6} 槽位  {s}\n", .{ tx_ring, ringSuffix(&bar_buf, tx_ring, ring_caps.tx) });
    out.print("  → Fill Ring (填充空闲环):     {d:<6} 槽位  {s}\n", .{ fill_ring, ringSuffix(&bar_buf, fill_ring, ring_caps.fill) });
    out.print("  → Completion Ring (发送完成): {d:<6} 槽位  {s}\n", .{ comp_ring, ringSuffix(&bar_buf, comp_ring, ring_caps.comp) });
    out.print("  → Mirror Ring (镜像旁路环):   {d:<6} 槽位\n", .{mirror_ring});
    out.print("  → Free Ring (内存复用环):     {d:<6} 槽位\n\n", .{free_ring});

    out.print("【3. 自适应动态批处理算法 (Adaptive EWMA Batching)】\n", .{});
    out.print("  • 平均批大小 (Avg Batch):    {s} 报文/批\n", .{intOrNa(&na[5], batch_opt, "avg_batch")});
    out.print("  • P95分位批 (P95 Batch):     {s} 报文/批\n", .{intOrNa(&na[6], batch_opt, "p95_batch")});
    out.print("  • 历史峰值批 (Max Batch):    {s} 报文/批\n", .{intOrNa(&na[7], batch_opt, "max_batch")});
    out.print("  • 统计采样总数 (Samples):    {s}\n\n", .{intOrNa(&na[8], batch_opt, "samples")});

    out.print("【4. 内核轮询与中断省电唤醒 (Polling & Wakeup Profiling)】\n", .{});
    out.print("  • 轮询系统调用 (Poll Calls): {s}\n", .{intOrNa(&na[9], wakeup_opt, "poll_calls")});
    out.print("  • 有效事件唤醒 (Poll Wake):  {s}\n", .{intOrNa(&na[10], wakeup_opt, "poll_wake_count")});
    out.print("  • 空转唤醒次数 (Empty Wake): {s}\n", .{intOrNa(&na[11], wakeup_opt, "empty_wakeup_count")});
}

test "nic: 数据源不可达显示 n/a，可达时与旧渲染逐字节一致" {
    const testing = std.testing;
    const stats = "rx_packets=1234\nrx_bytes=5678901\nerrors=0\n";
    var buf_a: [32]u8 = undefined;
    var buf_b: [32]u8 = undefined;

    try testing.expectEqualStrings("1234", intOrNa(&buf_a, stats, "rx_packets"));
    try testing.expectEqualStrings("0", intOrNa(&buf_a, stats, "errors"));
    try testing.expectEqualStrings("n/a", intOrNa(&buf_a, null, "rx_packets"));
    // 可达但缺键：保持旧语义（0），由 unavailable 名单负责说明源状态
    try testing.expectEqualStrings("0", intOrNa(&buf_a, stats, "no_such_key"));

    // 量级缩写路径与直接调 formatCount 完全等价（文本契约不因加固而漂移）
    try testing.expectEqualStrings(
        format.formatCount(&buf_b, format.parseKvInt(stats, "rx_packets")),
        qtyOrNa(&buf_a, stats, "rx_packets", false),
    );
    try testing.expectEqualStrings("n/a", qtyOrNa(&buf_a, null, "rx_bytes", true));
}

test "nic: calcRingPct calculations" {
    const testing = std.testing;

    try testing.expectApproxEqAbs(@as(f64, 0.0), calcRingPct(0, 2048.0).?, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 50.0), calcRingPct(1024, 2048.0).?, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 6.25), calcRingPct(128, 2048.0).?, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 100.0), calcRingPct(4096, 4096.0).?, 0.001);

    // 零容量/未知容量：不得返回 0%，必须为 "未知"
    try testing.expectEqual(@as(?f64, null), calcRingPct(100, 0.0));
    try testing.expectEqual(@as(?f64, null), calcRingPct(100, null));
}

// ============================================================================
// 三态渲染契约：健康 / 单源降级 / 全源不可达
//
// 为什么三态都要逐字节锁住：降级文案本身就是对外契约（n/a、占位值说明、失效源点名）。
// 只锁健康态的话，「把 n/a 改回 0」这类退化不会被任何用例拦住——而那正是最需要被看见的
// 失败模式（一串 0 会被读成「零丢包 / 零错」的反向结论）。
// 数据全走真实 UDS 替身（不直调内部函数）：连「命令发得对不对、连接数够不够」一起验。
// ============================================================================

const uds = @import("../tests/uds_server.zig");
const golden = @import("../tests/golden.zig");

// 下面五个 fixture 的键名与取值与 scripts/mock_daemon.py 逐字对齐（均取自 zlstack
// mgmt_writer 的真实输出），避免单测与 e2e 各自编一份数据。
const NIC_STATS = "rx_packets=1000\ntx_packets=900\nerrors=0\n";
const NIC_QUEUE =
    \\rx_ring_occupancy=512
    \\tx_ring_occupancy=100
    \\fill_ring_occupancy=128
    \\completion_ring_occupancy=64
    \\mirror_ring_occupancy=7
    \\free_ring_occupancy=3072
    \\rx_capacity=2048
    \\tx_capacity=2048
    \\fill_capacity=4096
    \\comp_capacity=4096
    \\
;
const NIC_BATCH = "avg_batch=16\np95_batch=32\nmax_batch=64\nsamples=120\n";
const NIC_WAKEUP = "poll_calls=5000\npoll_wake_count=4200\nempty_wakeup_count=800\nfutex_wake_count=0\n";
const NIC_DROP = "drop_total=3\nrx_drop=1\ntx_drop=0\nevent_queue_drop=1\nrx_queue_drop=1\n";

/// 三态共用驱动：起一个「一命令一连接」的替身 daemon，跑文本渲染并捕获 stdout。
/// `replies` 里没有前缀命中的命令 = 该数据源失效（替身回空响应，与真实 daemon 未实现该命令同形）。
/// max_conns=6：5 个数据源 + queryRingCapacities 再查一次 `show queue`（三态下都是 6 次连接）。
fn captureNicText(replies: []const uds.Reply, tag: []const u8) ![]const u8 {
    var sbuf: [96]u8 = undefined;
    const sock = try uds.testSockPath(&sbuf, tag);

    const t = try std.Thread.spawn(.{}, uds.serveIdle, .{ sock, replies, @as(usize, 6), @as(u32, 1_500) });
    defer t.join();

    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&ts, null);

    format.configureColor(.never, false);
    const allocator = std.heap.page_allocator;
    try out.beginCapture(allocator);
    try renderNic(allocator, sock, false);
    // out.err 不进捕获（见 output.zig），因此 golden 只锁 stdout：
    // 不可达诊断行的 errno 文案随环境变化，不得被写进逐字节契约。
    return out.endCapture() orelse error.NoCapture;
}

test "nic: 三态 golden — 全源健康（含百分比条与容量来源行）" {
    const replies = [_]uds.Reply{
        .{ .cmd = "show stats", .resp = NIC_STATS },
        .{ .cmd = "show queue", .resp = NIC_QUEUE },
        .{ .cmd = "show batch", .resp = NIC_BATCH },
        .{ .cmd = "show wakeup", .resp = NIC_WAKEUP },
        .{ .cmd = "show drop", .resp = NIC_DROP },
    };
    const got = try captureNicText(&replies, "nic-healthy");
    defer std.heap.page_allocator.free(got);
    try golden.compare(got, NIC_GOLDEN_HEALTHY, true);
}

test "nic: 三态 golden — 单源降级（show queue 失效：点名 + 占位值说明）" {
    const replies = [_]uds.Reply{
        .{ .cmd = "show stats", .resp = NIC_STATS },
        .{ .cmd = "show batch", .resp = NIC_BATCH },
        .{ .cmd = "show wakeup", .resp = NIC_WAKEUP },
        .{ .cmd = "show drop", .resp = NIC_DROP },
    };
    const got = try captureNicText(&replies, "nic-degraded");
    defer std.heap.page_allocator.free(got);
    try golden.compare(got, NIC_GOLDEN_DEGRADED, true);
}

test "nic: 三态 golden — 全源不可达（一个字段都不能伪装成 0）" {
    const testing = std.testing;
    // 不可达渲染会向 stderr 打「DATA SOURCE UNAVAILABLE」横幅：golden 比的是 stdout，
    // 横幅内容由 common.zig 自己的用例负责。这里隔离掉，否则绿色门禁满屏红字。
    out.quarantineStderr();
    defer out.restoreStderr();
    const no_replies: [0]uds.Reply = .{};
    const got = try captureNicText(&no_replies, "nic-unreachable");
    defer std.heap.page_allocator.free(got);
    try golden.compare(got, NIC_GOLDEN_UNREACHABLE, true);
    // 再上一道保险：文本里不得出现「错误计数: 0」这类会被读成健康的零
    try testing.expect(std.mem.indexOf(u8, got, "错误计数: n/a") != null);
    try testing.expect(std.mem.indexOf(u8, got, "错误计数: 0") == null);
}

/// 健康态：五个源全可达，百分比条与「容量来源: daemon show queue」行必须在位。
const NIC_GOLDEN_HEALTHY =
    \\
    \\================================================================================
    \\  [网卡物理层与硬件环水线] NIC Hardware IO & AF_XDP Ring Telemetry
    \\================================================================================
    \\
    \\【1. 物理网卡端口收发吞吐 (Physical Ingress / Egress)】
    \\  → 物理接收 (RX): 1000         报文  |  0 B           |  错误计数: 0
    \\  → 物理发送 (TX): 900          报文  |  0 B           |  网卡驱动丢包: 1 (队列满 1)
    \\
    \\【2. AF_XDP UMEM 内存环实时槽位水线 (Ring Occupancy)】
    \\  (容量来源: daemon show queue 实时下发 RX=2048 TX=2048 Fill=4096 Comp=4096)
    \\  → RX Ring (接收报文环):       512    槽位  [█████░░░░░░░░░░░░░░░]  25.0%
    \\  → TX Ring (发送排队环):       100    槽位  [░░░░░░░░░░░░░░░░░░░░]   4.9%
    \\  → Fill Ring (填充空闲环):     128    槽位  [░░░░░░░░░░░░░░░░░░░░]   3.1%
    \\  → Completion Ring (发送完成): 64     槽位  [░░░░░░░░░░░░░░░░░░░░]   1.6%
    \\  → Mirror Ring (镜像旁路环):   7      槽位
    \\  → Free Ring (内存复用环):     3072   槽位
    \\
    \\【3. 自适应动态批处理算法 (Adaptive EWMA Batching)】
    \\  • 平均批大小 (Avg Batch):    16 报文/批
    \\  • P95分位批 (P95 Batch):     32 报文/批
    \\  • 历史峰值批 (Max Batch):    64 报文/批
    \\  • 统计采样总数 (Samples):    120
    \\
    \\【4. 内核轮询与中断省电唤醒 (Polling & Wakeup Profiling)】
    \\  • 轮询系统调用 (Poll Calls): 5000
    \\  • 有效事件唤醒 (Poll Wake):  4200
    \\  • 空转唤醒次数 (Empty Wake): 800
;

/// 单源降级：只失效 `show queue`。这份 golden 的价值全在前三行——
/// 点名失效源、声明槽位读数 0 是占位值、声明无容量就不渲染百分比。
const NIC_GOLDEN_DEGRADED =
    \\
    \\================================================================================
    \\  [网卡物理层与硬件环水线] NIC Hardware IO & AF_XDP Ring Telemetry
    \\================================================================================
    \\
    \\  [数据源] 不可达: show queue —— 对应字段显示 n/a（不是 0）
    \\
    \\【1. 物理网卡端口收发吞吐 (Physical Ingress / Egress)】
    \\  → 物理接收 (RX): 1000         报文  |  0 B           |  错误计数: 0
    \\  → 物理发送 (TX): 900          报文  |  0 B           |  网卡驱动丢包: 1 (队列满 1)
    \\
    \\【2. AF_XDP UMEM 内存环实时槽位水线 (Ring Occupancy)】
    \\  [✗] show queue 数据源不可达：以下槽位读数 0 是占位值，不代表真实水位
    \\  (daemon 未下发环容量：仅显示占用槽位绝对值，不渲染百分比)
    \\  → RX Ring (接收报文环):       0      槽位  容量未知（daemon 未下发 capacity）
    \\  → TX Ring (发送排队环):       0      槽位  容量未知（daemon 未下发 capacity）
    \\  → Fill Ring (填充空闲环):     0      槽位  容量未知（daemon 未下发 capacity）
    \\  → Completion Ring (发送完成): 0      槽位  容量未知（daemon 未下发 capacity）
    \\  → Mirror Ring (镜像旁路环):   0      槽位
    \\  → Free Ring (内存复用环):     0      槽位
    \\
    \\【3. 自适应动态批处理算法 (Adaptive EWMA Batching)】
    \\  • 平均批大小 (Avg Batch):    16 报文/批
    \\  • P95分位批 (P95 Batch):     32 报文/批
    \\  • 历史峰值批 (Max Batch):    64 报文/批
    \\  • 统计采样总数 (Samples):    120
    \\
    \\【4. 内核轮询与中断省电唤醒 (Polling & Wakeup Profiling)】
    \\  • 轮询系统调用 (Poll Calls): 5000
    \\  • 有效事件唤醒 (Poll Wake):  4200
    \\  • 空转唤醒次数 (Empty Wake): 800
;

/// 全源不可达：计数类字段必须逐字报 n/a；环占用行保留 0 但上方必须有占位值声明
/// （那一段是 renderNic 里唯一允许 0 出现的位置，golden 把它一起锁死）。
const NIC_GOLDEN_UNREACHABLE =
    \\
    \\================================================================================
    \\  [网卡物理层与硬件环水线] NIC Hardware IO & AF_XDP Ring Telemetry
    \\================================================================================
    \\
    \\  [数据源] 不可达: show stats, show queue, show batch, show wakeup, show drop —— 对应字段显示 n/a（不是 0）
    \\
    \\【1. 物理网卡端口收发吞吐 (Physical Ingress / Egress)】
    \\  → 物理接收 (RX): n/a          报文  |  n/a           |  错误计数: n/a
    \\  → 物理发送 (TX): n/a          报文  |  n/a           |  网卡驱动丢包: N/A（show drop 不可达）
    \\
    \\【2. AF_XDP UMEM 内存环实时槽位水线 (Ring Occupancy)】
    \\  [✗] show queue 数据源不可达：以下槽位读数 0 是占位值，不代表真实水位
    \\  (daemon 未下发环容量：仅显示占用槽位绝对值，不渲染百分比)
    \\  → RX Ring (接收报文环):       0      槽位  容量未知（daemon 未下发 capacity）
    \\  → TX Ring (发送排队环):       0      槽位  容量未知（daemon 未下发 capacity）
    \\  → Fill Ring (填充空闲环):     0      槽位  容量未知（daemon 未下发 capacity）
    \\  → Completion Ring (发送完成): 0      槽位  容量未知（daemon 未下发 capacity）
    \\  → Mirror Ring (镜像旁路环):   0      槽位
    \\  → Free Ring (内存复用环):     0      槽位
    \\
    \\【3. 自适应动态批处理算法 (Adaptive EWMA Batching)】
    \\  • 平均批大小 (Avg Batch):    n/a 报文/批
    \\  • P95分位批 (P95 Batch):     n/a 报文/批
    \\  • 历史峰值批 (Max Batch):    n/a 报文/批
    \\  • 统计采样总数 (Samples):    n/a
    \\
    \\【4. 内核轮询与中断省电唤醒 (Polling & Wakeup Profiling)】
    \\  • 轮询系统调用 (Poll Calls): n/a
    \\  • 有效事件唤醒 (Poll Wake):  n/a
    \\  • 空转唤醒次数 (Empty Wake): n/a
;
