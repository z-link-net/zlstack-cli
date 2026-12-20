//! 连接统计视图：生命周期计数、新建/关闭/销毁速率。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;
const thresholds = @import("../thresholds.zig");

// ============================================================================
// 9. 连接生命周期与 Accept 链路统计 (conn-stats)
// ============================================================================
pub fn renderConnStats(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    const truncated_before = common.queryTruncated();
    const pipe_opt = queryUds(allocator, sock_path, "show pipeline");
    defer if (pipe_opt) |s| allocator.free(s);
    if (pipe_opt == null or common.queryTruncated() != truncated_before) {
        if (is_json) printJsonUnreachable("conn-stats", sock_path) else warnDaemonUnreachable("conn-stats 遥测 (show pipeline)", sock_path);
        return;
    }
    const pipe_str = pipe_opt.?;

    // 键集合严格对齐 daemon `show pipeline` 的 writePipelineField 输出。
    // 曾经解析过的 conn_alloc_fail / accept_claim / accept_complete /
    // accept_publish_via_connected / dispatch_* / rx_batch_* 全部是幽灵键：
    // 它们只存在于 daemon 内部结构体字段与 std.log 行里，管理面从不输出，
    // 读出来恒为 0 却被渲染成真实计数（健度判定也随之失真）。
    // 跨仓键名差集门禁 scripts/gate/check_cli_daemon_key_contract.py 会阻止此类回潮。

    // 1) 连接生命周期（真实键：conn_alloc / conn_established / conn_close / conn_destroy）
    const conn_alloc = format.parseKvIntOpt(pipe_str, "conn_alloc") orelse return invalidLifecycle(is_json, "conn_alloc");
    const conn_established = format.parseKvIntOpt(pipe_str, "conn_established") orelse return invalidLifecycle(is_json, "conn_established");
    const conn_close = format.parseKvIntOpt(pipe_str, "conn_close") orelse return invalidLifecycle(is_json, "conn_close");
    const conn_destroy = format.parseKvIntOpt(pipe_str, "conn_destroy") orelse return invalidLifecycle(is_json, "conn_destroy");
    if (conn_destroy > conn_alloc) return invalidLifecycle(is_json, "conn_destroy");
    const live = conn_alloc - conn_destroy;
    const est_live: u64 = if (conn_established >= conn_close) conn_established - conn_close else 0;
    const close_pending: u64 = if (conn_close >= conn_destroy) conn_close - conn_destroy else 0;

    // 2) Accept 发布/消费（真实键：accept_publish / accept_consume）
    const accept_publish = format.parseKvInt(pipe_str, "accept_publish");
    const accept_consume = format.parseKvInt(pipe_str, "accept_consume");
    const accept_pending: u64 = if (accept_publish >= accept_consume) accept_publish - accept_consume else 0;
    const ctrl_accept_received = format.parseKvInt(pipe_str, "ctrl_accept_received");
    const ctrl_accept_processed = format.parseKvInt(pipe_str, "ctrl_accept_processed");
    const ctrl_accept_failed = format.parseKvInt(pipe_str, "ctrl_accept_failed");
    const ctrl_accept_would_block = format.parseKvInt(pipe_str, "ctrl_accept_would_block");
    const ctrl_accept_bad_fd = format.parseKvInt(pipe_str, "ctrl_accept_bad_fd");
    const ctrl_accept_stale_generation = format.parseKvInt(pipe_str, "ctrl_accept_stale_generation");
    const ctrl_accept_listener_not_found = format.parseKvInt(pipe_str, "ctrl_accept_listener_not_found");
    const ctrl_accept_other = format.parseKvInt(pipe_str, "ctrl_accept_other");
    const ctrl_close_received = format.parseKvInt(pipe_str, "ctrl_close_received");
    const ctrl_close_processed = format.parseKvInt(pipe_str, "ctrl_close_processed");
    const ctrl_close_pending: u64 = if (ctrl_close_received >= ctrl_close_processed) ctrl_close_received - ctrl_close_processed else 0;

    // 3) SHM 推送与投递批处理（取代幽灵 dispatch_* / rx_batch_*）
    const shm_push_ok = format.parseKvInt(pipe_str, "shm_push_ok");
    const shm_push_fail = format.parseKvInt(pipe_str, "shm_push_fail");
    const completion_push_ok = format.parseKvInt(pipe_str, "completion_push_ok");
    const completion_push_full = format.parseKvInt(pipe_str, "completion_push_full");
    const delivery_batch_calls = format.parseKvInt(pipe_str, "delivery_batch_calls");
    const delivery_batch_items = format.parseKvInt(pipe_str, "delivery_batch_items");
    const delivery_batch_max = format.parseKvInt(pipe_str, "delivery_batch_max");
    const delivery_retry_items = format.parseKvInt(pipe_str, "delivery_retry_items");
    const delivery_pending_items = format.parseKvInt(pipe_str, "delivery_pending_items");

    if (is_json) {
        const delivery_avg_items: u64 = if (delivery_batch_calls > 0) delivery_batch_items / delivery_batch_calls else 0;
        const data_str = std.fmt.allocPrint(allocator,
            \\{{"conn_lifecycle":{{"alloc":{d},"established":{d},"close":{d},"destroy":{d},"live":{d},"est_live":{d},"close_pending_gc":{d}}},"accept_chain":{{"publish":{d},"consume":{d},"pending_gap":{d}}},"ctrl_accept":{{"received":{d},"processed":{d},"failed":{d},"would_block":{d},"bad_fd":{d},"stale_generation":{d},"listener_not_found":{d},"other":{d}}},"ctrl_close":{{"received":{d},"processed":{d},"pending_gap":{d}}},"shm_push":{{"ok":{d},"fail":{d},"completion_ok":{d},"completion_full":{d}}},"delivery_batch":{{"calls":{d},"items":{d},"max":{d},"avg_items":{d},"retry_items":{d},"pending_items":{d}}}}}
        , .{
            conn_alloc,         conn_established,             conn_close,                     conn_destroy,         live,                  est_live,             close_pending,
            accept_publish,     accept_consume,               accept_pending,                 ctrl_accept_received, ctrl_accept_processed, ctrl_accept_failed,   ctrl_accept_would_block,
            ctrl_accept_bad_fd, ctrl_accept_stale_generation, ctrl_accept_listener_not_found, ctrl_accept_other,    ctrl_close_received,   ctrl_close_processed, ctrl_close_pending,
            shm_push_ok,        shm_push_fail,                completion_push_ok,             completion_push_full, delivery_batch_calls,  delivery_batch_items, delivery_batch_max,
            delivery_avg_items, delivery_retry_items,         delivery_pending_items,
        }) catch {
            common.recordViewFailure();
            printJsonEnvelope("conn-stats", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(data_str);
        printJsonEnvelope("conn-stats", data_str);
        return;
    }

    // 一条 print 里的每个计数值必须占用独立缓冲区：
    // formatCount 就地写入并返回该缓冲区的切片，同一次调用里复用同一个缓冲区时，
    // 后一个写入会覆写前一个切片正在引用的字节（曾把 conn_alloc=1200 显示成 "9400"、
    // shm_push_ok=4180 显示成 "0180"），且 Zig 的参数求值顺序不保证，问题极难靠肉眼复现。
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[连接生命周期与 Accept 链路统计] Connection Lifecycle & Accept Chain Diagnostics{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    // 1. 连接生命周期概览
    out.print("{s}[1. 连接生命周期 (ALLOC -> ESTABLISHED -> CLOSE -> DESTROY)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  Alloc: {s}{s}{s}   Establish: {s}{s}{s}   Close: {s}{s}{s}   Destroy: {s}{s}{s}\n", .{
        format.ansi(.green),  format.formatCount(&b1, conn_alloc),       format.ansi(.reset),
        format.ansi(.green),  format.formatCount(&b2, conn_established), format.ansi(.reset),
        format.ansi(.yellow), format.formatCount(&b3, conn_close),       format.ansi(.reset),
        format.ansi(.dim),    format.formatCount(&b4, conn_destroy),     format.ansi(.reset),
    });
    out.print("  {s}注：daemon 管理面不输出 alloc 失败计数，此处不推定“分配零失败”{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    const live_color = switch (thresholds.countLevel(live, thresholds.current.conn_live_elevated, thresholds.current.conn_live_warn)) {
        .saturated => format.ansi(.red),
        .warn => format.ansi(.yellow),
        else => format.ansi(.green),
    };
    out.print("  Live (alloc-destroy):       {s}{s}{s}   Established Live: {s}{d}{s}   Close Pending GC: {s}{d}{s}\n\n", .{
        live_color,                                                                                             format.formatCount(&b1, live), format.ansi(.reset),
        format.ansi(.green),                                                                                    est_live,                      format.ansi(.reset),
        if (close_pending >= thresholds.current.conn_pending_warn) format.ansi(.yellow) else format.ansi(.dim), close_pending,                 format.ansi(.reset),
    });

    // 2. Accept 发布/消费（真实来自主数据源的 accept_publish / accept_consume）
    out.print("{s}[2. Accept 发布/消费链路]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  Publish: {s:<10}   Consume: {s:<10}   Pending Gap: {s}{d}{s}\n", .{
        format.formatCount(&b1, accept_publish),
        format.formatCount(&b2, accept_consume),
        if (accept_pending >= thresholds.current.conn_pending_warn) format.ansi(.yellow) else format.ansi(.dim),
        accept_pending,
        format.ansi(.reset),
    });

    // 3. 控制面 IPC 生命周期
    out.print("\n{s}[3. 控制面 IPC 生命周期 (accept_conn / close_conn)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  Accept IPC:  Received={s:<10} Processed={s:<10} Failed={s:<10}  WouldBlock={s:<10}\n", .{
        format.formatCount(&b1, ctrl_accept_received),
        format.formatCount(&b2, ctrl_accept_processed),
        format.formatCount(&b3, ctrl_accept_failed),
        format.formatCount(&b4, ctrl_accept_would_block),
    });
    out.print("  Accept Err:  BadFd={s:<10} StaleGen={s:<10} ListenerNF={s:<10} Other={s:<10}\n", .{
        format.formatCount(&b1, ctrl_accept_bad_fd),
        format.formatCount(&b2, ctrl_accept_stale_generation),
        format.formatCount(&b3, ctrl_accept_listener_not_found),
        format.formatCount(&b4, ctrl_accept_other),
    });
    const close_gap = ctrl_close_pending;
    out.print("  Close IPC:   Received={s:<10} Processed={s:<10} Gap (pending): {s}{d}{s}\n\n", .{
        format.formatCount(&b1, ctrl_close_received),
        format.formatCount(&b2, ctrl_close_processed),
        if (close_gap >= thresholds.current.conn_pending_warn) format.ansi(.yellow) else format.ansi(.dim),
        close_gap,
        format.ansi(.reset),
    });

    // 4. SHM 推送与投递批处理
    out.print("{s}[4. SHM 推送与 Delivery Batch 统计]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    const shm_total = shm_push_ok + shm_push_fail;
    const shm_fail_pct: f64 = if (shm_total > 0) @as(f64, @floatFromInt(shm_push_fail)) * 100.0 / @as(f64, @floatFromInt(shm_total)) else 0;
    const comp_total = completion_push_ok + completion_push_full;
    const comp_full_pct: f64 = if (comp_total > 0) @as(f64, @floatFromInt(completion_push_full)) * 100.0 / @as(f64, @floatFromInt(comp_total)) else 0;
    const delivery_avg_items: u64 = if (delivery_batch_calls > 0) delivery_batch_items / delivery_batch_calls else 0;
    out.print("  SHM Push:  Ok={s:<10} Fail={s:<10} ({d:.1}%)   Completion: Ok={s:<10} Full={s:<10} ({d:.1}%)\n", .{
        format.formatCount(&b1, shm_push_ok),
        format.formatCount(&b2, shm_push_fail),
        shm_fail_pct,
        format.formatCount(&b3, completion_push_ok),
        format.formatCount(&b4, completion_push_full),
        comp_full_pct,
    });
    out.print("  Delivery:  Calls={s:<10} Items={s:<10} AvgBatch={d} Max={s:<10}\n", .{
        format.formatCount(&b1, delivery_batch_calls),
        format.formatCount(&b2, delivery_batch_items),
        delivery_avg_items,
        format.formatCount(&b3, delivery_batch_max),
    });
    out.print("  Backlog:   RetryItems={s:<10} PendingItems={s:<10}\n", .{
        format.formatCount(&b1, delivery_retry_items),
        format.formatCount(&b2, delivery_pending_items),
    });

    // 5. 健康判定（只用 daemon 真实输出的键裁决，幽灵键不参与）
    out.print("\n{s}[5. 健康判定]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}生效阈值（ZLSTACK_CLI_THRESHOLDS 可覆盖）: live_warn={d} pending_warn={d}{s}\n", .{
        format.ansi(.dim), thresholds.current.conn_live_warn, thresholds.current.conn_pending_warn, format.ansi(.reset),
    });
    var healthy = true;
    if (close_pending >= thresholds.current.conn_pending_warn) {
        healthy = false;
        out.print("  {s}[!] Close Pending GC 积压: {d} (destroy 回收滞后){s}\n", .{ format.ansi(.yellow), close_pending, format.ansi(.reset) });
    }
    if (ctrl_accept_bad_fd > 0) {
        healthy = false;
        out.print("  {s}[!] Accept BadFd: {d} 次 (zlink_conn 被 unbind 导致空指针访问){s}\n", .{ format.ansi(.yellow), ctrl_accept_bad_fd, format.ansi(.reset) });
    }
    if (shm_push_fail > 0) {
        healthy = false;
        out.print("  {s}[!] SHM 推送失败: {d} (SPSC ring 不可用/app 未就绪){s}\n", .{ format.ansi(.yellow), shm_push_fail, format.ansi(.reset) });
    }
    if (completion_push_full > 0) {
        healthy = false;
        out.print("  {s}[!] Completion ring 满: {d} (app 消费滞后，已背压){s}\n", .{ format.ansi(.yellow), completion_push_full, format.ansi(.reset) });
    }
    if (accept_pending >= thresholds.current.conn_pending_warn) {
        healthy = false;
        out.print("  {s}[!] Accept 待发/消费缺口: {d}{s}\n", .{ format.ansi(.yellow), accept_pending, format.ansi(.reset) });
    }
    if (healthy) {
        out.print("  {s}[✓ HEALTHY] 连接生命周期正常，无异常积压或丢包{s}\n", .{ format.ansi(.green), format.ansi(.reset) });
    }
    out.print("\n", .{});
}

fn invalidLifecycle(is_json: bool, comptime field: []const u8) void {
    common.recordViewFailure();
    if (is_json) {
        printJsonEnvelope("conn-stats", "{\"error\":\"invalid_telemetry\",\"field\":\"" ++ field ++ "\"}");
    } else {
        out.err("错误: show pipeline 的连接计数 {s} 缺失或无效\n", .{field});
    }
}

/// 真实 `show pipeline` 响应节选（键名与顺序取自 daemon writePipelineField）。
/// 兼做“幽灵键回归护栏”：daemon 从不输出 conn_alloc_fail / dispatch_* / rx_batch_*，
/// 这里不写它们，视图也不得再读它们。
const PIPELINE_FIXTURE =
    \\rx_packets=980000
    \\accept_publish=1150
    \\accept_consume=1100
    \\completion_push_ok=4200
    \\completion_push_full=0
    \\shm_push_ok=4180
    \\shm_push_fail=20
    \\conn_alloc=1200
    \\conn_established=1180
    \\conn_close=1000
    \\conn_destroy=940
    \\ctrl_accept_received=1150
    \\ctrl_accept_processed=1140
    \\ctrl_accept_failed=6
    \\ctrl_accept_would_block=4
    \\ctrl_accept_bad_fd=0
    \\ctrl_accept_stale_generation=1
    \\ctrl_accept_listener_not_found=2
    \\ctrl_accept_other=3
    \\ctrl_close_received=1000
    \\ctrl_close_processed=980
    \\delivery_batch_calls=300
    \\delivery_batch_items=1800
    \\delivery_batch_max=16
    \\delivery_retry_items=40
    \\delivery_pending_items=12
    \\execution_typed=1500
    \\tx_submit=2600
    \\cq_completion=2590
;

test "conn_stats: 从真实 pipeline 文本解析计数与派生量" {
    const testing = std.testing;
    try testing.expectEqual(@as(u64, 1200), format.parseKvInt(PIPELINE_FIXTURE, "conn_alloc"));
    try testing.expectEqual(@as(u64, 940), format.parseKvInt(PIPELINE_FIXTURE, "conn_destroy"));
    try testing.expectEqual(@as(u64, 20), format.parseKvInt(PIPELINE_FIXTURE, "shm_push_fail"));
    try testing.expectEqual(@as(u64, 16), format.parseKvInt(PIPELINE_FIXTURE, "delivery_batch_max"));

    // 派生量（生命周期/链路缺口）：下溢必须钳到 0，不能回绕成天量数字
    const close_pending: u64 = if (1000 >= 940) 1000 - 940 else 0;
    try testing.expectEqual(@as(u64, 60), close_pending);
    const accept_pending: u64 = if (1150 >= 1100) 1150 - 1100 else 0;
    try testing.expectEqual(@as(u64, 50), accept_pending);
    const close_underflow: u64 = if (1000 >= 1200) 1000 - 1200 else 0;
    try testing.expectEqual(@as(u64, 0), close_underflow);

    // 幽灵键回归护栏：daemon 不输出→读取恒 0，所以它们绝不能重新出现在视图里
    try testing.expectEqual(@as(u64, 0), format.parseKvInt(PIPELINE_FIXTURE, "conn_alloc_fail"));
    try testing.expectEqual(@as(u64, 0), format.parseKvInt(PIPELINE_FIXTURE, "dispatch_dropped"));
    try testing.expectEqual(@as(u64, 0), format.parseKvInt(PIPELINE_FIXTURE, "rx_batch_calls"));
}

test "conn_stats: 渲染契约 golden（完整数据通路：UDS 回放→解析→文本）" {
    const testing = std.testing;
    const uds = @import("../tests/uds_server.zig");

    var sbuf: [96]u8 = undefined;
    const sock = try uds.testSockPath(&sbuf, "conn-golden");
    const replies = [_]uds.Reply{.{ .cmd = "show pipeline", .resp = PIPELINE_FIXTURE }};
    const t = try std.Thread.spawn(.{}, uds.serve, .{ sock, &replies, @as(usize, 1) });
    defer t.join();

    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&ts, null);

    // 渲染必须可复现：关掉 ANSI 色码，否则 golden 会随 TTY 环境飘
    format.configureColor(.never, false);
    const allocator = std.heap.page_allocator;
    try out.beginCapture(allocator);
    try renderConnStats(allocator, sock, false);
    const got = out.endCapture() orelse return testing.expect(false);
    defer allocator.free(got);

    try testing.expect(got.len > 0 and got[got.len - 1] == '\n');
    try testing.expect(std.mem.indexOf(u8, got, "\x1b[") == null); // 色码不得进 golden

    const golden = @import("../tests/golden.zig");
    try golden.compare(got, CONN_GOLDEN, true);
}

/// 渲染契约 golden：取自 PIPELINE_FIXTURE 经完整通路（UDS 回放→解析→渲染）的真实输出。
/// 视图分节/标签/顺序/数值任一变动都会在此暴露，而不是靠人肉看一次截图。
const CONN_GOLDEN =
    \\
    \\================================================================================
    \\  [连接生命周期与 Accept 链路统计] Connection Lifecycle & Accept Chain Diagnostics
    \\================================================================================
    \\
    \\[1. 连接生命周期 (ALLOC -> ESTABLISHED -> CLOSE -> DESTROY)]
    \\  Alloc: 1200   Establish: 1180   Close: 1000   Destroy: 940
    \\  注：daemon 管理面不输出 alloc 失败计数，此处不推定“分配零失败”
    \\  Live (alloc-destroy):       260   Established Live: 180   Close Pending GC: 60
    \\
    \\[2. Accept 发布/消费链路]
    \\  Publish: 1150         Consume: 1100         Pending Gap: 50
    \\
    \\[3. 控制面 IPC 生命周期 (accept_conn / close_conn)]
    \\  Accept IPC:  Received=1150       Processed=1140       Failed=6           WouldBlock=4
    \\  Accept Err:  BadFd=0          StaleGen=1          ListenerNF=2          Other=3
    \\  Close IPC:   Received=1000       Processed=980        Gap (pending): 20
    \\
    \\[4. SHM 推送与 Delivery Batch 统计]
    \\  SHM Push:  Ok=4180       Fail=20         (0.5%)   Completion: Ok=4200       Full=0          (0.0%)
    \\  Delivery:  Calls=300        Items=1800       AvgBatch=6 Max=16
    \\  Backlog:   RetryItems=40         PendingItems=12
    \\
    \\[5. 健康判定]
    \\  生效阈值（ZLSTACK_CLI_THRESHOLDS 可覆盖）: live_warn=50000 pending_warn=100
    \\  [!] SHM 推送失败: 20 (SPSC ring 不可用/app 未就绪)
;

test "conn_stats: JSON 信封契约（字段名与值对齐，幽灵键不得出现）" {
    const testing = std.testing;
    const uds = @import("../tests/uds_server.zig");

    var sbuf: [96]u8 = undefined;
    const sock = try uds.testSockPath(&sbuf, "conn-json");
    const replies = [_]uds.Reply{.{ .cmd = "show pipeline", .resp = PIPELINE_FIXTURE }};
    const t = try std.Thread.spawn(.{}, uds.serve, .{ sock, &replies, @as(usize, 1) });
    defer t.join();

    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&ts, null);

    const allocator = std.heap.page_allocator;
    try out.beginCapture(allocator);
    try renderConnStats(allocator, sock, true);
    const got = out.endCapture() orelse return testing.expect(false);
    defer allocator.free(got);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, got, .{});
    defer parsed.deinit();
    const envelope = parsed.value.object.get("data").?;
    const lifecycle = envelope.object.get("conn_lifecycle").?;
    try testing.expectEqual(@as(i64, 1200), lifecycle.object.get("alloc").?.integer);
    try testing.expectEqual(@as(i64, 260), lifecycle.object.get("live").?.integer);
    try testing.expectEqual(@as(i64, 60), lifecycle.object.get("close_pending_gc").?.integer);

    // 旧视图在此处伪造 alloc_fail/dispatch/rx_batch 三个零值段落
    try testing.expect(lifecycle.object.get("alloc_fail") == null);
    try testing.expect(envelope.object.get("dispatch") == null);
    try testing.expect(envelope.object.get("rx_batch") == null);

    const shm = envelope.object.get("shm_push").?;
    try testing.expectEqual(@as(i64, 20), shm.object.get("fail").?.integer);
    const accept = envelope.object.get("accept_chain").?;
    try testing.expectEqual(@as(i64, 50), accept.object.get("pending_gap").?.integer);
}

test "conn_stats: 数据源不可达时 JSON 不得伪造零值" {
    const testing = std.testing;
    const allocator = std.heap.page_allocator;
    format.configureColor(.never, false);

    try out.beginCapture(allocator);
    try renderConnStats(allocator, "/tmp/zlstack-cli-definitely-absent.sock", true);
    const got = out.endCapture() orelse return testing.expect(false);
    defer allocator.free(got);

    try testing.expect(std.mem.indexOf(u8, got, "unreachable") != null);
    try testing.expect(std.mem.indexOf(u8, got, "conn_lifecycle") == null);
}

test "conn_stats: 积压阈值来自 thresholds（env 可覆盖）" {
    const testing = std.testing;
    defer thresholds.current = .{};

    const pending: u64 = 150;
    try testing.expect(pending >= thresholds.current.conn_pending_warn);
    // 覆盖到 200 后同一读数不再判积压：证明判定跟着唯一来源走
    _ = thresholds.applyOverrides("conn_pending_warn=200");
    try testing.expect(pending < thresholds.current.conn_pending_warn);
    // 连接数着色同样跟阈值走：15000 默认是提示档，抬高 elevated 后回到 ok
    try testing.expectEqual(thresholds.Level.warn, thresholds.countLevel(15_000, thresholds.current.conn_live_elevated, thresholds.current.conn_live_warn));
    _ = thresholds.applyOverrides("conn_live_elevated=20000");
    try testing.expectEqual(thresholds.Level.ok, thresholds.countLevel(15_000, thresholds.current.conn_live_elevated, thresholds.current.conn_live_warn));
}

test "conn_stats: destroy ratio calculation" {
    const testing = std.testing;
    const conn_alloc: u64 = 10000;
    const conn_destroy: u64 = 9500;
    const destroy_ratio: f64 = if (conn_alloc > 0)
        @as(f64, @floatFromInt(conn_destroy)) / @as(f64, @floatFromInt(conn_alloc)) * 100.0
    else
        0.0;
    try testing.expect(destroy_ratio > 94.9 and destroy_ratio < 95.1);
}

test "conn_stats: zero alloc edge case" {
    const testing = std.testing;
    const conn_alloc: u64 = 0;
    const conn_destroy: u64 = 0;
    const live: u64 = if (conn_alloc >= conn_destroy) conn_alloc - conn_destroy else 0;
    try testing.expectEqual(@as(u64, 0), live);
    const destroy_ratio: f64 = if (conn_alloc > 0)
        @as(f64, @floatFromInt(conn_destroy)) / @as(f64, @floatFromInt(conn_alloc)) * 100.0
    else
        0.0;
    try testing.expectEqual(@as(f64, 0.0), destroy_ratio);
}
