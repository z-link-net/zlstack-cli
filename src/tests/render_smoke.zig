//! 全视图渲染冒烟。
//!
//! 存在意义：Zig 是惰性编译，没有被任何测试引用的函数不会在 `zig build test` 里
//! 实例化——曾经 `zig build test` 全绿而 `zig build` 失败，只因 renderCcStats 的
//! JSON 格式串里 `{{`/`}}` 没配对。本测试把每个视图的文本分支与 JSON 分支都真跑
//! 一遍，同时锁定两件事：
//!   1) 视图能被渲染（含格式串 comptime 正确性）且执行不报错；
//!   2) 文本分支有输出且不混 ANSI；JSON 分支必须是可解析对象（自带信封时 view/data 齐全）。
//! 数据源是 tests/uds_server.zig 的回放替身，不依赖真实 daemon。

const std = @import("std");
const views = @import("../views.zig");
const format = @import("../format.zig");
const out = @import("../output.zig");
const uds = @import("uds_server.zig");

// ── 回放载荷：键名/列序取自 zlstack daemon 的真实 `show *` 输出 ──
const INFO =
    \\Version: 0.0.0-smoke
    \\MgmtSchema: zlstack.mgmt/v1
    \\Kernel: 6.14.0-smoke
    \\Pid: 4321
    \\ZeroCopyConfigured: true
    \\Backend: af_xdp
    \\Workers: 6
    \\Shards: 6
    \\Conns: 12
    \\Listeners: 4
    \\Pressure: configured=true production_enabled=false enabled=false reason=smoke
;
const KV_STATS = "rx_packets=1000\ntx_packets=900\nerrors=0\n";
const PIPELINE =
    \\rx_packets=1000
    \\conn_alloc=40
    \\conn_established=38
    \\conn_close=32
    \\conn_destroy=30
    \\accept_publish=38
    \\accept_consume=38
    \\ctrl_accept_received=38
    \\ctrl_accept_processed=37
    \\ctrl_close_received=32
    \\ctrl_close_processed=30
    \\shm_push_ok=880
    \\shm_push_fail=0
    \\completion_push_ok=850
    \\completion_push_full=0
    \\delivery_batch_calls=120
    \\delivery_batch_items=880
    \\delivery_batch_max=16
    \\delivery_retry_items=0
    \\delivery_pending_items=4
    \\tx_enqueue=900
    \\tx_alloc=900
    \\tx_submit=900
    \\cq_completion=850
    \\tx_recycled=850
    \\tx_free=850
    \\tx_invalid=0
    \\tx_ring_full=0
    \\rx_recycled=1000
;
const TX =
    \\tx_packets=900
    \\tx_bytes=57600
    \\tx_ring_occupancy=100
    \\completion_ring_occupancy=64
    \\copy_calls=0
    \\copy_bytes=0
    \\app_tx_mode=typed_descriptor
    \\delivery_queue_depth_avg=3
    \\delivery_queue_depth_max=9
    \\flush_avg_batch=8
    \\flush_items=960
    \\lend_present=1
    \\lend_active=1
    \\lend_mode=1
    \\lend_free=1200
    \\lend_count=2048
    \\lend_high=1536
    \\lend_low=512
    \\lend_switches=3
;
const DROP = "drop_total=3\nrx_drop=1\ntx_drop=0\nevent_queue_drop=1\nrx_queue_drop=1\n";
const CAPACITY =
    \\CAPACITY sample_window=1000ms
    \\stage=parse arrivals_per_sec=12000 processed_per_sec=11000 utilization_pct=91.6
    \\system_capacity=11000
    \\bottleneck=stage:parse
;
// 逐键取自 zlstack mgmt_writer.writeQueueText：CLI 解析的是 kv 键，不是表格
const QUEUE =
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
;
const WORKERS =
    \\SHARD QUEUE LOAD RX_PKTS TX_PKTS
    \\0 0 90000 120000 118000
    \\1 1 30000 40000 39000
;
const IO_PLANE =
    \\RUNNING QUEUES RUNTIMES FLOW_ROUTES LISTENER_ROUTES PHYSICAL_OWNER FAILURE_REASON
    \\true 2 2 1 1 q0/owner1 none
;
const SS =
    \\Netid  State      Recv-Q Send-Q Local Address:Port  Peer Address:Port   Tag
    \\tcp    LISTEN     0      0      10.0.0.1:8080        *:*                 app-a
    \\tcp    ESTAB      0      0      10.0.0.1:8080        10.9.9.9:55555      app-a
;
// `show stage` 的键与顺序照抄 writeStageText（早先伪造的 `STAGE P50_US P99_US` 表头表
// daemon 从不输出，top 的饥饿违例因此永远只能跑「未下发」分支）。
const STAGE =
    \\poll_calls=50000
    \\poll_ns=125000000
    \\app_parse_calls=1200
    \\app_parse_ns=5200000
    \\app_handler_calls=1150
    \\app_handler_ns=9800000
    \\protocol_progress_stall=0
    \\event_starvation=0
    \\tx_starvation=0
    \\tx_backend_send_pkts=900
;
// 分位数只经 writePrometheusText 的 zlstack_latency_*{stage=..} 导出（latency/top 的时延表以此为准）
const PROM =
    \\# TYPE zlstack_rx_packets counter
    \\zlstack_rx_packets 1000
    \\zlstack_tx_packets 900
    \\# TYPE zlstack_latency_count counter
    \\zlstack_latency_count{stage="handler"} 5000
    \\zlstack_latency_avg_us{stage="handler"} 8.4
    \\zlstack_latency_p50_us{stage="handler"} 7.2
    \\zlstack_latency_p90_us{stage="handler"} 11.5
    \\zlstack_latency_p99_us{stage="handler"} 22.1
    \\zlstack_latency_p999_us{stage="handler"} 45.0
    \\zlstack_latency_max_us{stage="handler"} 120.0
    \\zlstack_latency_count{stage="parse"} 1200
    \\zlstack_latency_p99_us{stage="parse"} 20.0
    \\zlstack_latency_count{stage="tx_send"} 900
    \\zlstack_latency_p99_us{stage="tx_send"} 18.8
;
const APP_RUNTIME =
    \\APP_RUNTIME_COUNT 1 COPIED 1 TRUNCATED false
    \\APP_ID RUNTIME_SLOT GENERATION RUNNING SPSC_LANES SPSC_READY SPSC_DEPTH
    \\1 1 1 true SPSC_LANES=q0:depth=10:max=64:pops=100 10 10
;
const MIRROR = "enabled=false\ndev_name=zl0\nsample_rate=1\nport_filter=0\nmirrored_packets=0\ndropped_packets=0\nqueue_occupancy=0\n";

// writeAllJson 的真实形态：view:"all" + data 下 7 个分区（每个分区自带 schema_version/view）。
// 早先这份 fixture 是自创的 {instance,throughput,latency,...} 顶层表，daemon 从不输出。
const ALL_JSON =
    \\{"schema_version":1,"view":"all","data":{
    \\"flow":{"schema_version":1,"view":"flow","ingress_packets":1000,"processing_packets":1150,"egress_packets":900,"dropped_packets":3},
    \\"queue":{"schema_version":1,"view":"queue","rx_ring_occupancy":512,"tx_ring_occupancy":100,"completion_ring_occupancy":64,"rx_capacity":2048,"tx_capacity":2048,"fill_capacity":4096,"comp_capacity":4096},
    \\"batch":{"schema_version":1,"view":"batch","avg_batch":16,"p95_batch":32,"max_batch":64,"samples":120},
    \\"drop":{"schema_version":1,"view":"drop","drop_total":3,"rx_drop":1,"tx_drop":2,"errors":0,"event_queue_depth":4,"event_queue_drop":1,"rx_queue_drop":1},
    \\"tx":{"schema_version":1,"view":"tx","tx_packets":900,"tx_bytes":57600,"tx_ring_occupancy":100,"completion_ring_occupancy":64,"copy_calls":0,"copy_bytes":0},
    \\"pipeline":{"schema_version":1,"view":"pipeline","rx_packets":1000,"conn_established":40,"execution_typed":1,"tx_enqueue":900,"tx_submit":900,"cq_completion":850},
    \\"capacity":{"schema_version":1,"view":"capacity","system_capacity":11000,"bottleneck_stage":"parse","bottleneck":"stage:parse","stages":[]}}}
;
// writeStageJson 是平铺累计计数器（从不包含分位数）——旧 fixture 编造了 p50_us/p99_us
const STAGE_JSON =
    \\{"schema_version":1,"view":"stage","poll_calls":50000,"app_parse_calls":1200,"app_handler_calls":1150,"protocol_progress_stall":0,"event_starvation":0,"tx_starvation":0}
;
const PIPELINE_JSON = "{\"rx_packets\":1000,\"tx_packets\":900,\"conn_alloc\":40,\"conn_destroy\":30}";
const TX_JSON = "{\"tx_packets\":900,\"tx_enqueue\":900,\"tx_ring_full\":0,\"tx_invalid\":0}";
const DROP_JSON = "{\"drop_total\":3,\"rx_drop\":1,\"tx_drop\":0}";
const CAPACITY_JSON = "{\"system_capacity\":11000,\"bottleneck\":\"stage:parse\"}";
// 取自 writeQueueJsonBody：顶层平铺对象（早先伪造的 per-queue 数组形态 daemon 从不输出）
const QUEUE_JSON = "{\"schema_version\":1,\"view\":\"queue\",\"rx_ring_occupancy\":512,\"tx_ring_occupancy\":100,\"fill_ring_occupancy\":128,\"completion_ring_occupancy\":64,\"mirror_ring_occupancy\":7,\"free_ring_occupancy\":3072,\"rx_capacity\":2048,\"tx_capacity\":2048,\"fill_capacity\":4096,\"comp_capacity\":4096}";
// writeFlowJsonBody 的真实形态（旧 fixture 的 {"flows":[]} daemon 从不输出）
const FLOW_JSON = "{\"schema_version\":1,\"view\":\"flow\",\"ingress_packets\":1000,\"processing_packets\":1150,\"egress_packets\":900,\"dropped_packets\":3}";
const IO_PLANE_JSON = "{\"running\":true,\"queue_count\":2,\"runtime_count\":2,\"flow_route_count\":1,\"listener_route_count\":1,\"failure_reason\":\"none\",\"physical_owners\":[{\"queue_id\":0,\"owner_id\":1}]}";

/// 注意顺序：前缀匹配取第一条，`-json` 变体必须排在同名纯文本命令之前。
const REPLIES = [_]uds.Reply{
    .{ .cmd = "show all-json", .resp = ALL_JSON ++ "\n" },
    .{ .cmd = "show stage-json", .resp = STAGE_JSON ++ "\n" },
    .{ .cmd = "show pipeline-json", .resp = PIPELINE_JSON ++ "\n" },
    .{ .cmd = "show tx-json", .resp = TX_JSON ++ "\n" },
    .{ .cmd = "show drop-json", .resp = DROP_JSON ++ "\n" },
    .{ .cmd = "show capacity-json", .resp = CAPACITY_JSON ++ "\n" },
    .{ .cmd = "show queue-json", .resp = QUEUE_JSON ++ "\n" },
    .{ .cmd = "show flow-json", .resp = FLOW_JSON ++ "\n" },
    .{ .cmd = "show batch-json", .resp = "{\"avg_batch\":16,\"p95_batch\":32,\"max_batch\":64,\"samples\":120}\n" },
    .{ .cmd = "show wakeup-json", .resp = "{\"poll_calls\":5000,\"poll_wake_count\":4200,\"empty_wakeup_count\":800,\"futex_wake_count\":0}\n" },
    .{ .cmd = "show io-plane-json", .resp = IO_PLANE_JSON ++ "\n" },
    .{ .cmd = "show io-plane", .resp = IO_PLANE ++ "\n" },
    .{ .cmd = "show workers", .resp = WORKERS ++ "\n" },
    .{ .cmd = "show queue", .resp = QUEUE ++ "\n" },
    .{ .cmd = "show listeners", .resp = "ID,WORKER,PORT,ACTIVE,ZLINK_BOUND,BACKEND_BOUND,XSKMAP_READY,INGRESS_READY,LAST_ERROR\n1,0,8080,true,true,true,true,true,-\n" },
    .{ .cmd = "show sockets", .resp = SS ++ "\n" },
    .{ .cmd = "show ss", .resp = SS ++ "\n" },
    .{ .cmd = "show flow", .resp = FLOW_JSON ++ "\n" },
    .{ .cmd = "show stage", .resp = STAGE ++ "\n" },
    .{ .cmd = "show pipeline", .resp = PIPELINE ++ "\n" },
    .{ .cmd = "show tx", .resp = TX ++ "\n" },
    .{ .cmd = "show drop", .resp = DROP ++ "\n" },
    .{ .cmd = "show capacity", .resp = CAPACITY ++ "\n" },
    .{ .cmd = "show batch", .resp = "avg_batch=16\np95_batch=32\nmax_batch=64\nsamples=120\n" },
    .{ .cmd = "show wakeup", .resp = "poll_calls=5000\npoll_wake_count=4200\nempty_wakeup_count=800\nfutex_wake_count=0\n" },
    .{ .cmd = "show app-runtime", .resp = APP_RUNTIME ++ "\n" },
    .{ .cmd = "show prometheus", .resp = PROM },
    .{ .cmd = "show stats", .resp = KV_STATS },
    .{ .cmd = "show info", .resp = INFO ++ "\n" },
    .{ .cmd = "mirror status", .resp = MIRROR },
};

/// 统一签名：各视图的错误集不同，无法直接放进同一张函数指针表，
/// 因此把错误归集到 last_error，由测试逐次断言“没有出错”。
var last_error: ?anyerror = null;

const RunFn = *const fn (allocator: std.mem.Allocator, sock: []const u8, is_json: bool) void;

/// 包装 (allocator, sock, is_json) 三参视图
fn wrap3(comptime f: anytype) RunFn {
    return struct {
        fn call(a: std.mem.Allocator, sock: []const u8, j: bool) void {
            f(a, sock, j) catch |err| {
                last_error = err;
            };
        }
    }.call;
}

/// 包装需要 latency_file 的视图（top/latency）：本用例固定传 null（不读离线文件）
fn wrapLatency(comptime f: anytype) RunFn {
    return struct {
        fn call(a: std.mem.Allocator, sock: []const u8, j: bool) void {
            f(a, sock, j, null) catch |err| {
                last_error = err;
            };
        }
    }.call;
}

/// doctor 多一份 stats 路径：故意给不存在的路径，验证它降级而不是崩
fn wrapDoctor(comptime f: anytype) RunFn {
    return struct {
        fn call(a: std.mem.Allocator, sock: []const u8, j: bool) void {
            f(a, sock, j, null, "/tmp/zlstack-cli-smoke-absent.stats") catch |err| {
                last_error = err;
            };
        }
    }.call;
}

/// ss 多一份过滤选择子：冒烟用默认值（全量、原序），过滤分支由 ss.zig 单测覆盖
fn wrapSs(comptime f: anytype) RunFn {
    return struct {
        fn call(a: std.mem.Allocator, sock: []const u8, j: bool) void {
            f(a, sock, j, .{}) catch |err| {
                last_error = err;
            };
        }
    }.call;
}

const Case = struct {
    name: []const u8,
    run: RunFn,
};

const CASES = [_]Case{
    .{ .name = "top", .run = wrapLatency(views.renderTop) },
    .{ .name = "flow", .run = wrap3(views.renderNic) },
    .{ .name = "latency", .run = wrapLatency(views.renderLatency) },
    .{ .name = "pipeline", .run = wrap3(views.renderPipeline) },
    .{ .name = "tx", .run = wrap3(views.renderTx) },
    .{ .name = "drop", .run = wrap3(views.renderDrop) },
    .{ .name = "capacity", .run = wrap3(views.renderCapacity) },
    .{ .name = "ss", .run = wrapSs(views.renderSs) },
    .{ .name = "workers", .run = wrap3(views.renderWorkers) },
    .{ .name = "io-plane", .run = wrap3(views.renderIoPlane) },
    .{ .name = "conn-stats", .run = wrap3(views.renderConnStats) },
    .{ .name = "ring-depth", .run = wrap3(views.renderRingDepth) },
    .{ .name = "bpf-state", .run = wrap3(views.renderBpfState) },
    .{ .name = "cc-stats", .run = wrap3(views.renderCcStats) },
    .{ .name = "diag-latency", .run = wrap3(views.runDiagLatency) },
    .{ .name = "diag-drop", .run = wrap3(views.runDiagDrop) },
    .{ .name = "diag-capacity", .run = wrap3(views.runDiagCapacity) },
    .{ .name = "doctor", .run = wrapDoctor(views.renderDoctor) },
};

// 注：`stats`/`all`/`mirror` 的渲染入口在 main.zig 里（不在 views 模块），
// 由 `zig build`（CLI CI 与本仓 ci_gate 都会编可执行文件）保证它们能被实例化。

test "render smoke: 每个视图的文本与 JSON 分支都能渲染" {
    const testing = std.testing;

    var sbuf: [96]u8 = undefined;
    const sock = try uds.testSockPath(&sbuf, "smoke");
    // 连接次数不固定（部分视图一次发多条查询），用空闲退出避免 join 卡死
    const t = try std.Thread.spawn(.{}, uds.serveIdle, .{ sock, &REPLIES, @as(usize, 512), @as(u32, 250) });
    defer t.join();

    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&ts, null);

    format.configureColor(.never, false);
    const allocator = std.heap.page_allocator;

    for (CASES) |c| {
        // 1) 文本分支：必须有输出，且关掉颜色后不得残留 ANSI
        last_error = null;
        try out.beginCapture(allocator);
        c.run(allocator, sock, false);
        try testing.expectEqual(@as(?anyerror, null), last_error); // 视图内部报错即失败
        const text = out.endCapture() orelse return testing.expect(false);
        defer allocator.free(text);
        if (text.len == 0) {
            std.debug.print("视图 {s} 文本分支无输出\n", .{c.name});
            return testing.expect(false);
        }
        try testing.expect(std.mem.indexOf(u8, text, "\x1b[") == null);

        // 2) JSON 分支：必须是可解析的信封，且带 view/data 两个契约字段
        last_error = null;
        try out.beginCapture(allocator);
        c.run(allocator, sock, true);
        try testing.expectEqual(@as(?anyerror, null), last_error);
        const js = out.endCapture() orelse return testing.expect(false);
        defer allocator.free(js);

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, js, " \t\r\n"), .{}) catch {
            std.debug.print("视图 {s} 的 JSON 输出不可解析: {s}\n", .{ c.name, js });
            return testing.expect(false);
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            std.debug.print("视图 {s} 的 JSON 输出不是对象\n", .{c.name});
            return testing.expect(false);
        }
        // 信封契约（printJsonEnvelope 固定下发的 7 个键）：消费方只能依赖这份名单。
        const envelope_keys = [_][]const u8{ "schema", "command", "sample_mode", "truncated", "instance", "ts_ms", "data" };
        for (envelope_keys) |k| {
            if (parsed.value.object.get(k) == null) {
                std.debug.print("视图 {s} 的 JSON 信封缺少键 {s}\n", .{ c.name, k });
                return testing.expect(false);
            }
        }
        try testing.expectEqualStrings("zlstack.cli/v1", parsed.value.object.get("schema").?.string);
        try testing.expect(parsed.value.object.get("data") != null);
    }
}
