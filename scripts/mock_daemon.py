#!/usr/bin/env python3
"""zlstack-cli 端到端 mock daemon（验证 CLI 输出契约用，非生产代码）。"""
import json
import os
import socket
import sys

SOCK = sys.argv[1] if len(sys.argv) > 1 else "/tmp/zlstack-e2e-mock.sock"
# MOCK_NO_LEND=1 模拟旧版 daemon：不向 show tx 下发 lend_* 字段（验证 CLI fail-closed）
NO_LEND = os.environ.get("MOCK_NO_LEND") == "1"
# MOCK_OLD_INFO=1 模拟未下发身份行的旧 daemon：show info 无 Version/MgmtSchema
# （验证 CLI 的跨仓版本/schema 漂移告警，而不是静默当成一致）
OLD_INFO = os.environ.get("MOCK_OLD_INFO") == "1"
# EXPECT_TEXT_JSON=1 模拟根本不认识 `*-json` 变体的旧 daemon：回退成纯文本。
# （验证 CLI 不会把文本原样拼进 JSON 信封，造成下游解析整条失败）
TEXT_JSON = os.environ.get("EXPECT_TEXT_JSON") == "1"
# EXPECT_TEXT_REPLY=1 模拟「回答不是 JSON、但也没说 Unknown」的 daemon（例如旧版本把 -json 当普通 show 回文本）。
TEXT_REPLY = os.environ.get("EXPECT_TEXT_REPLY") == "1"
# EXPECT_NO_PROM=1 模拟早于「延迟直方图导出」的 daemon：`show prometheus` 回 Unknown command。
# 要验的行为：此时 queryUds 拿到 null 而 errno 仍是 .SUCCESS —— 成因只能来自回复分类
# （CLI 侧 common.classifyUnreachable）；按 errno 归因会印出「问不到：无错误（errno=0）」。
NO_PROM = os.environ.get("EXPECT_NO_PROM") == "1"
# MOCK_FAIL_CMDS="show_queue,show_batch" 模拟**单个数据源**失效（其余仍正常）。
# 要验的行为：CLI 必须把对应字段报成「不可用」而不是 0，并整体以 rc=3（部分降级）退出。
# 旧实现只在「全部数据源失败」时才告警，单源失效表现为一串 0，读起来像一切正常。
# 命令里的空格写成下划线：shell 侧 `env $VAR` 传参不能被空格劈开。
FAIL_CMDS = {s.strip().replace("_", " ") for s in os.environ.get("MOCK_FAIL_CMDS", "").split(",") if s.strip()}
# MOCK_STEP=N：每次请求让计数器 +N，用于验证 --watch-diff 能报出真实增量与速率。
# 默认 0 = 完全静态（既有断言的基准值不变）。
STEP = int(os.environ.get("MOCK_STEP", "0"))
INCOMPLETE_CONN_STATS = os.environ.get("MOCK_INCOMPLETE_CONN_STATS", "")
# MOCK_NOT_READY=1 模拟“zlstackd 已起、第一个 App 尚未注册”的窗口：daemon 可达，
# 但对非 runtime-free 的 show 子命令回一行横幅（与真实 mgmt_server 同形）。
# 真实口径：zlstack src/observability/mgmt_server.zig 的 isRuntimeFreeSubcommand 只放行
# stats/trace/flow/queue/batch/wakeup（含 flow-json/queue-json/batch-json/wakeup-json）
# 与 prometheus/metrics；其余 show 子命令在 runtime.getOrNull() 为 null 时回横幅。
# 要验的行为：CLI 不得把横幅当遥测解析（旧实现会渲染一屏 0 + rc=0 伪健康）。
NOT_READY = os.environ.get("MOCK_NOT_READY") == "1"
NOT_READY_BANNER = b"runtime not initialized; waiting for first App registration\n"
RUNTIME_FREE_SUBS = {
    "stats", "trace", "flow", "queue", "batch", "wakeup",
    "flow-json", "queue-json", "batch-json", "wakeup-json",
    "prometheus", "metrics",
}
# 已服务的请求数（只在 MOCK_STEP>0 时参与数值计算）
TICK = 0

INFO_TAIL = (
    "Kernel: 6.14.0-verify\n"
    "Pid: 4321\n"
    "ZeroCopyConfigured: true\n"
    "Backend: af_xdp\n"
    "Workers: 6\n"
    "Shards: 6\n"
    "Conns: 12\n"
    "Listeners: 4\n"
    "Pressure: configured=true production_enabled=false enabled=false reason=mock\n"
)

# 与 src/common/version.zig 的 INFO_IDENTITY_FORMAT 逐键对齐：身份行在 Kernel 之前
INFO = (
    "Version: 0.0.0-mock\n"
    "MgmtSchema: zlstack.mgmt/v1\n"
) + INFO_TAIL

# `show workers`：SHARD/QUEUE/LOAD/RX_PKTS/TX_PKTS 表（含一个空转队列，验证偏斜判定）
WORKERS = (
    "SHARD    QUEUE    LOAD       RX_PKTS    TX_PKTS   \n"
    "0        0        90000      120000     118000    \n"
    "1        1        30000      40000      39000     \n"
    "2        2        0          0          0         \n"
    "3        3        45000      60000      58000     \n"
)

# `show io-plane`：表头 + 单行值（列顺序取自 writeIoPlaneText）
IO_PLANE = (
    "RUNNING QUEUES RUNTIMES FLOW_ROUTES LISTENER_ROUTES PHYSICAL_OWNER FAILURE_REASON\n"
    "true 6 6 12 4 q0/owner1,q1/owner2 none\n"
)

IO_PLANE_JSON = json.dumps({
    "running": True,
    "queue_count": 6,
    "runtime_count": 6,
    "flow_route_count": 12,
    "listener_route_count": 4,
    "failure_reason": "none",
    "physical_owners": [
        {"queue_id": 0, "owner_id": 1},
        {"queue_id": 1, "owner_id": 2},
    ],
})

# `show queue`：kv 形态逐键取自 zlstack src/observability/mgmt_writer.zig 的 writeQueueText。
# CLI 侧 nic/ring-depth/top/bpf-state 解析的是 rx_ring_occupancy 这类 kv 键，不是表格；
# 早先的 fixture 误用表头形态，导致所有 mock 用例里环占用恒为 0、容量分支从未被执行。
QUEUE = (
    "rx_ring_occupancy=512\n"
    "tx_ring_occupancy=100\n"
    "fill_ring_occupancy=128\n"
    "completion_ring_occupancy=64\n"
    "mirror_ring_occupancy=7\n"
    "free_ring_occupancy=3072\n"
    "rx_capacity=2048\n"
    "tx_capacity=2048\n"
    "fill_capacity=4096\n"
    "comp_capacity=4096\n"
)

# `show queue-json`：同上，取自 writeQueueJsonBody（顶层是平铺对象，不是 per-queue 数组）
QUEUE_BODY = {
    "schema_version": 1,
    "view": "queue",
    "rx_ring_occupancy": 512,
    "tx_ring_occupancy": 100,
    "fill_ring_occupancy": 128,
    "completion_ring_occupancy": 64,
    "mirror_ring_occupancy": 7,
    "free_ring_occupancy": 3072,
    "rx_capacity": 2048,
    "tx_capacity": 2048,
    "fill_capacity": 4096,
    "comp_capacity": 4096,
}
QUEUE_JSON = json.dumps(QUEUE_BODY)

LISTENERS = (
    "ID,WORKER,PORT,ACTIVE,ZLINK_BOUND,BACKEND_BOUND,XSKMAP_READY,INGRESS_READY,LAST_ERROR\n"
    "1,0,8080,true,true,true,true,true,-\n"
    "2,1,8081,false,true,true,true,true,-\n"
)

SOCKETS = (
    "Netid  State      Recv-Q Send-Q Local Address:Port               Peer Address:Port                Tag\n"
    "tcp    LISTEN     0      0      10.0.0.1:8080              *:*                   app-a\n"
    "tcp    ESTAB      0      0      10.0.0.1:8080              10.9.9.9:55555        app-a\n"
)

# 延迟直方图：writePrometheusText 逐阶段导出 7 个指标（count/avg_us/p50_us/p90_us/
# p99_us/p999_us/max_us + stage 标签），count==0 的阶段不导出。CLI 的 latency/top
# 只认这份出口，因此必须在这里保真，否则「表里有行」在真 daemon 上永远不成立。
LATENCY_HIST = {
    "accept": (120, 15.0, 12.0, 25.0, 60.0, 90.0, 120.0),
    "parse": (1200, 4.3, 3.1, 8.0, 20.0, 41.0, 88.0),
    "handler": (1150, 8.4, 7.2, 11.5, 22.1, 45.0, 120.0),
    "tx_send": (900, 6.1, 5.0, 9.4, 18.8, 33.0, 70.0),
}


def latency_hist_lines() -> str:
    out_lines = [
        "# TYPE zlstack_latency_count counter\n",
        "# TYPE zlstack_latency_avg_us gauge\n",
        "# TYPE zlstack_latency_p50_us gauge\n",
        "# TYPE zlstack_latency_p90_us gauge\n",
        "# TYPE zlstack_latency_p99_us gauge\n",
        "# TYPE zlstack_latency_p999_us gauge\n",
        "# TYPE zlstack_latency_max_us gauge\n",
    ]
    for stage, (cnt, avg, p50, p90, p99, p999, mx) in LATENCY_HIST.items():
        out_lines.append('zlstack_latency_count{{stage="{s}"}} {d}\n'.format(s=stage, d=cnt))
        for metric, v in (
            ("avg_us", avg), ("p50_us", p50), ("p90_us", p90),
            ("p99_us", p99), ("p999_us", p999), ("max_us", mx),
        ):
            out_lines.append('zlstack_latency_{m}{{stage="{s}"}} {v:.1f}\n'.format(m=metric, s=stage, v=v))
    return "".join(out_lines)


PROM = (
    "# HELP zlstack_rx_packets RX packets\n"
    "# TYPE zlstack_rx_packets counter\n"
    "zlstack_rx_packets 1000\n"
    "zlstack_tx_packets 900\n"
) + latency_hist_lines()

# runtime 未初始化时 prometheus 的真实出口（mgmt_server.zig 里 prometheus/metrics 的 else 分支）
NOT_READY_PROM = b"# runtime not initialized; waiting for first App registration\nzlstack_runtime_initialized 0\n"

# `show stats`：键逐个取自 writeStats（rx/tx 包与字节 + errors）。
# 缺了 rx_bytes/tx_bytes 时，CLI 的带宽列会永远只会跑 n/a 分支，真实解析路径反而没被走过。
STATS = "rx_packets=1000\ntx_packets=900\nrx_bytes=64000\ntx_bytes=57600\nerrors=0\n"


def stats_text(tick: int) -> str:
    """MOCK_STEP 下递增的 stats（rx/tx 涨，errors 不动：watch-diff 断言只看 rx/tx 有增量）。"""
    if STEP == 0:
        return STATS
    d = tick * STEP
    return "rx_packets={}\ntx_packets={}\nrx_bytes={}\ntx_bytes={}\nerrors=0\n".format(
        1000 + d, 900 + d, 64 * (1000 + d), 64 * (900 + d)
    )

# `show stage`：逐键照抄 zlstack src/observability/mgmt_writer.zig 的 writeStageText。
# 旧 fixture 是一张 `STAGE P50_US P99_US` 表头表——daemon 从不输出这种形态；
# 用它跑出来的“绿”只证明了解析器能解析自己编的格式。
STAGE_KEYS = {
    "poll_calls": 50000, "poll_ns": 125000000,
    "backend_rx_calls": 3100, "backend_rx_ns": 8200000,
    "zlink_ingest_calls": 1000, "zlink_ingest_ns": 4100000,
    "app_recv_calls": 900, "app_recv_ns": 3900000,
    "app_parse_calls": 1200, "app_parse_ns": 5200000,
    "app_handler_calls": 1150, "app_handler_ns": 9800000,
    "app_pipeline_steps": 1150,
    "forward_shm_control_events": 40, "forward_shm_data_events": 900,
    "rx_poll_yields": 17, "ingest_budget_yields": 3, "advance_budget_yields": 2,
    "event_budget_yields": 1, "tx_budget_yields": 4, "reclaim_budget_yields": 0,
    "advance_time_budget_exceeded": 0, "stage_consecutive_rounds": 6,
    "stage_backlog_on_yield": 12, "stage_rx_inclusive_ns": 4100000,
    "stage_protocol_inclusive_ns": 9800000, "stage_event_inclusive_ns": 210000,
    "stage_tx_inclusive_ns": 3300000,
    # 三个饥饿/停滞违例计数器：top 视图的“饥饿违例”绿路径必须能拿到 0
    "protocol_progress_stall": 0, "event_starvation": 0, "tx_starvation": 0,
    "pending_replay_hits": 5, "pending_replay_requeues": 2,
    "pending_replay_clears": 5, "pending_replay_duplicates": 0,
    "app_send_attempts": 900, "app_send_wouldblock": 1,
    "completion_send_ready_calls": 850, "app_send_calls": 880, "app_send_ns": 2900000,
    "zig_api_send_calls": 870, "zig_api_recv_calls": 900,
    "tx_flush_iterations": 880, "tx_flush_empty_breaks": 30,
    "tx_flush_poll_calls": 120, "tx_flush_poll_ns": 600000,
    "tx_flush_engine_ns": 1400000, "tx_backend_send_calls": 870,
    "tx_backend_send_ns": 2600000, "tx_backend_send_pkts": 900,
    "tx_backend_send_partial": 3,
}
# writeStageText 的键序（也是 CLI 侧人读到的顺序）
STAGE_ORDER = [
    "poll_calls", "poll_ns", "backend_rx_calls", "backend_rx_ns",
    "zlink_ingest_calls", "zlink_ingest_ns", "app_recv_calls", "app_recv_ns",
    "app_parse_calls", "app_parse_ns", "app_handler_calls", "app_handler_ns",
    "app_pipeline_steps", "forward_shm_control_events", "forward_shm_data_events",
    "rx_poll_yields", "ingest_budget_yields", "advance_budget_yields",
    "event_budget_yields", "tx_budget_yields", "reclaim_budget_yields",
    "advance_time_budget_exceeded", "stage_consecutive_rounds", "stage_backlog_on_yield",
    "stage_rx_inclusive_ns", "stage_protocol_inclusive_ns", "stage_event_inclusive_ns",
    "stage_tx_inclusive_ns", "protocol_progress_stall", "event_starvation", "tx_starvation",
    "pending_replay_hits", "pending_replay_requeues", "pending_replay_clears",
    "pending_replay_duplicates", "app_send_attempts", "app_send_wouldblock",
    "completion_send_ready_calls", "app_send_calls", "app_send_ns",
    "zig_api_send_calls", "zig_api_recv_calls", "tx_flush_iterations",
    "tx_flush_empty_breaks", "tx_flush_poll_calls", "tx_flush_poll_ns",
    "tx_flush_engine_ns", "tx_backend_send_calls", "tx_backend_send_ns",
    "tx_backend_send_pkts", "tx_backend_send_partial",
]
assert set(STAGE_ORDER) == set(STAGE_KEYS), "stage fixture 与 writeStageText 键集必须逐字对齐"
STAGE = "".join("{}={}\n".format(k, STAGE_KEYS[k]) for k in STAGE_ORDER)

# `show stage-json`：writeStageJson 是**平铺**对象（view:"stage"），只有累计计数器。
# 分位数（p50/p90/p99）daemon 只经 show prometheus 的 zlstack_latency_* 导出。
STAGE_JSON = json.dumps({
    "schema_version": 1,
    "view": "stage",
    **{k: STAGE_KEYS[k] for k in STAGE_ORDER},
})

# `show all-json`：真实形态是 writeAllJson 的 `{"schema_version":..,"view":"all","data":{7 个分区}}`，
# 每个分区又是一个带自己 schema_version/view 的平铺对象。旧 fixture 自创的
# `{"instance":{..},"throughput":{..}}` daemon 从不输出，top -j 的透出口径因此一直在水下。
# 分区里的键名均取自对应 write*JsonBody（取值是本机的代表值，子集是允许的下发缺省）。
# ── 逐视图形态的单一来源（文本与 JSON、独立命令与 all-json 共用同一份数值）───
# 每个 JSON 的键集合/嵌套形态逐字取自 zlstack src/observability/mgmt_writer.zig 的
# write<View>JsonBody；capacity 的文本取自 capacity_model.renderLine（" | " 分隔的 8 阶段），
# stages[] 元素取自 writeCapacityJsonBody。
# 曾经的偷懒：tx/pipeline/capacity/drop/flow/batch/wakeup 的 `-json` 一律回 `{"mock":true}`。
# 后果不是"少几个字段"，而是 CLI 里所有**解析**这些 JSON 的路径（diag-latency 取
# spsc_rx_depth/tx_submit、diag-capacity 取 stages）在门禁里恒为 null，
# "一串 n/a + INDETERMINATE" 被当成正常输出固化下来。
def flow_json_body(ingress: int, egress: int) -> dict:
    # processing_packets = stage.app_handler_calls（daemon 就是这么取的）
    return {"schema_version": 1, "view": "flow", "ingress_packets": ingress,
            "processing_packets": STAGE_KEYS["app_handler_calls"], "egress_packets": egress,
            "dropped_packets": 3}


def batch_json_body() -> dict:
    return {"schema_version": 1, "view": "batch", "avg_batch": 16,
            "p95_batch": 32, "max_batch": 64, "samples": 120}


def wakeup_json_body() -> dict:
    return {"schema_version": 1, "view": "wakeup", "poll_calls": 5000,
            "poll_wake_count": 4200, "empty_wakeup_count": 800, "futex_wake_count": 0}


def drop_json_body() -> dict:
    return {"schema_version": 1, "view": "drop", "drop_total": 3, "rx_drop": 1,
            "tx_drop": 2, "errors": 0, "event_queue_depth": 4,
            "event_queue_drop": 1, "rx_queue_drop": 1}


def tx_json_body(tx_packets: int) -> dict:
    # lend 在 JSON 里是**嵌套对象**（daemon: "lend":{active,mode,free,count,high,low,switches}），
    # 与文本的 flat lend_* 键不同形；未发布时是 null，不是 0。
    lend = None if NO_LEND else {"active": True, "mode": 1, "free": 1200, "count": 2048,
                                 "high": 1536, "low": 512, "switches": 3}
    return {"schema_version": 1, "view": "tx", "tx_packets": tx_packets,
            "tx_bytes": 57600, "tx_ring_occupancy": 100, "completion_ring_occupancy": 64,
            "copy_calls": 0, "copy_bytes": 0,
            "copy_len_le_64": 0, "copy_len_65_128": 0, "copy_len_129_512": 0,
            "copy_len_gt_512": 0,
            "delivery_queue_depth_avg": 3, "delivery_queue_depth_max": 9,
            "delivery_queue_depth_samples": 120, "flush_avg_batch": 8, "flush_items": 960,
            "lend": lend}


def pipeline_json_body(rx_packets: int, tx_packets: int) -> dict:
    # 取值与 show pipeline 文本夹具对齐（conn_established=38 / execution_typed=880 /
    # cq_completion=850）：两个视图对同一个量给出不同数字，"保真"就退化成自证清白。
    return {"schema_version": 1, "view": "pipeline", "spsc_rx_depth": 10,
            "spsc_rx_packets": 880, "spsc_completion_depth": 4, "rx_packets": rx_packets,
            "conn_established": 38, "execution_typed": 880, "tx_enqueue": tx_packets,
            "tx_submit": tx_packets, "cq_completion": 850, "accept_publish": 38,
            "accept_consume": 38}


# capacity 的 8 个阶段名取自 daemon capacity_model.stage_names（"parse" 这类名字 daemon 从不下发）
CAPACITY_STAGES = (
    # (stage, arr/s, proc/s, util%, d_p50, d_p90, d_max, wait_us, svc_us, backpressure)
    ("accept_ingress", 1000.0, 1000.0, 12, 2, 8, 16, 5, 12, 0),
    ("register_routing", 980.0, 980.0, 18, 3, 10, 24, 8, 18, 0),
    ("af_xdp_rx", 12000.0, 11000.0, 91, 40, 96, 128, 30, 45, 2),
    ("shm_fwd", 880.0, 880.0, 22, 4, 12, 30, 6, 9, 0),
    ("protocol_engine", 11000.0, 11000.0, 55, 6, 20, 48, 12, 26, 0),
    ("app_http", 1000.0, 1000.0, 33, 1, 4, 8, 4, 15, 0),
    ("app_send_tx", 900.0, 900.0, 27, 2, 6, 12, 3, 11, 0),
    ("nic_tx_completion", 850.0, 850.0, 19, 1, 5, 10, 2, 8, 0),
)
CAPACITY_WINDOW_US = 1000000
CAPACITY_SYSTEM_RPS = 11000
CAPACITY_BOTTLENECK = 2  # 利用率最高的一级（daemon 按 util 选 bottleneck）


def capacity_text_body() -> str:
    parts = ["CAPACITY window={}us".format(CAPACITY_WINDOW_US)]
    for st in CAPACITY_STAGES:
        parts.append("{}[arr={:.1f}/s proc={:.1f}/s util={}% d[p50={} p90={} max={}] "
                     "w={}us svc={}us bp={}]".format(st[0], st[1], st[2], st[3], st[4],
                                                     st[5], st[6], st[7], st[8], st[9]))
    bn = CAPACITY_STAGES[CAPACITY_BOTTLENECK]
    parts.append("system_capacity={} rps".format(CAPACITY_SYSTEM_RPS))
    parts.append("bottleneck~{}(util={}%) [当前观测利用率最高阶段，多瓶颈时非唯一主要原因]".format(bn[0], bn[3]))
    return " | ".join(parts) + "\n"


def capacity_json_body() -> dict:
    return {
        "schema_version": 1, "view": "capacity", "system_capacity": CAPACITY_SYSTEM_RPS,
        # bottleneck_stage 是**枚举下标**（int），bottleneck 是裸阶段名：旧 fixture 写的
        # "bottleneck_stage":"parse" + "bottleneck":"stage:parse" 两个都不是 daemon 形态。
        "bottleneck_stage": CAPACITY_BOTTLENECK, "bottleneck": CAPACITY_STAGES[CAPACITY_BOTTLENECK][0],
        "stages": [{"stage": st[0], "arrival_rate": st[1], "processed_rate": st[2],
                    "utilization": st[3], "queue_depth_p50": st[4], "queue_depth_max": st[6]}
                   for st in CAPACITY_STAGES],
    }


def all_json_body(ingress: int, egress: int) -> dict:
    # 分区直接复用逐视图的构造器：`show all-json` 与 7 个独立 `*-json` 不可能互相矛盾。
    return {
        "schema_version": 1,
        "view": "all",
        "data": {
            "flow": flow_json_body(ingress, egress),
            "queue": QUEUE_BODY,
            "batch": batch_json_body(),
            "drop": drop_json_body(),
            "tx": tx_json_body(egress),
            "pipeline": pipeline_json_body(ingress, egress),
            "capacity": capacity_json_body(),
        },
    }


ALL_JSON = json.dumps(all_json_body(1000, 900))


def all_json_text(tick: int) -> str:
    if STEP == 0:
        return ALL_JSON
    d = tick * STEP
    return json.dumps(all_json_body(1000 + d, 900 + d))


def json_reply(cmd: str, payload: bytes) -> bytes:
    """`*-json` 变体的三种回法：正常 JSON / 旧 daemon 回 Unknown / 回非 JSON 纯文本。"""
    if TEXT_JSON:
        return b"Unknown command: " + cmd.encode() + b"\n"
    if TEXT_REPLY:
        return b"rx_packets=1000\navg_batch=16\n"
    return payload


def respond(cmd: bytes, tick: int = 0) -> bytes:
    c = cmd.strip().decode("utf-8", "replace")
    # 单源失效：不回任何数据（客户端读到 EOF 得到空响应），由 CLI 侧负责降级与退出码
    for prefix in FAIL_CMDS:
        if c.startswith(prefix):
            return b""
    # 命令不被承认（旧版本 daemon）：回 Unknown 横幅，连接层是完全成功的
    if NO_PROM and c.startswith("show prometheus"):
        return b"Unknown command: " + c.encode() + b"\n"
    # runtime 未就绪：与真实 daemon 逐字同形的一行横幅（非空文本，旧 CLI 会把它当数据）
    if NOT_READY and c.startswith("show "):
        sub = c[len("show "):].split(" ", 1)[0]
        if sub not in RUNTIME_FREE_SUBS:
            return NOT_READY_BANNER
    if c == "show info":
        return (INFO_TAIL if OLD_INFO else INFO).encode()
    if c == "show workers":
        return WORKERS.encode()
    if c == "show io-plane":
        return IO_PLANE.encode()
    if c == "show io-plane-json":
        return IO_PLANE_JSON.encode()
    if c.startswith("log set-level"):
        level = c.split(" ", 2)[2] if len(c.split(" ", 2)) > 2 else "info"
        return ("Log level set to {}\n".format(level)).encode()
    if c == "show queue":
        return QUEUE.encode()
    if c == "show queue-json":
        return json_reply(c, (QUEUE_JSON + "\n").encode())
    if c == "show listeners":
        return LISTENERS.encode()
    if c == "show sockets" or c == "show ss":
        return SOCKETS.encode()
    if c == "show prometheus":
        # prometheus 是 runtime-free 的，但未就绪时真实 daemon 回的是这两行，不是全量指标
        return NOT_READY_PROM if NOT_READY else PROM.encode()
    if c == "show stats":
        return stats_text(tick).encode()
    if c == "show stage":
        return STAGE.encode()
    if c == "show stage-json":
        return json_reply(c, (STAGE_JSON + "\n").encode())
    if c == "show all-json":
        # 旧 daemon 也不认 all-json；让它跟其它 -json 变体一致地降级，
        # 否则 top -j 的直通防护在 mock 里永远跑不到。
        return json_reply(c, all_json_text(tick).encode())
    if c == "show app-runtime":
        return (
            "APP_RUNTIME_COUNT 1 COPIED 1 TRUNCATED false\n"
            "APP_ID RUNTIME_SLOT GENERATION RUNNING SPSC_LANES SPSC_READY SPSC_DEPTH\n"
            "1 1 1 true SPSC_LANES=q0:depth=10:max=64:pops=100 10 10\n"
        ).encode()
    if c == "show capacity":
        # 逐字取自 capacity_model.renderLine：" | " 分隔的 8 阶段 + system_capacity + bottleneck~<stage>
        # （旧 fixture 自创的 stage=parse 形态 daemon 从不输出，CLI 的 " | " 分支因此在水下）
        return capacity_text_body().encode()
    if c == "show tx":
        base = (
            "tx_packets=900\n"
            "tx_bytes=57600\n"
            "tx_ring_occupancy=100\n"
            "completion_ring_occupancy=64\n"
            "copy_calls=0\n"
            "copy_bytes=0\n"
            "copy_len_le_64=0\ncopy_len_65_128=0\ncopy_len_129_512=0\ncopy_len_gt_512=0\n"
            "app_tx_mode=typed_descriptor\n"
            "delivery_queue_depth_avg=3\n"
            "delivery_queue_depth_max=9\n"
            "delivery_queue_depth_samples=120\n"
            "flush_avg_batch=8\n"
            "flush_items=960\n"
        )
        if not NO_LEND:
            base += (
                "lend_present=1\n"
                "lend_active=1\n"
                "lend_mode=1\n"
                "lend_free=1200\n"
                "lend_count=2048\n"
                "lend_high=1536\n"
                "lend_low=512\n"
                "lend_switches=3\n"
            )
        return base.encode()
    if c == "show pipeline":
        if INCOMPLETE_CONN_STATS == "missing":
            return b"conn_established=2\n"
        if INCOMPLETE_CONN_STATS == "invalid":
            return b"conn_alloc=2\nconn_established=2\nconn_close=0\nconn_destroy=n/a\n"
        if INCOMPLETE_CONN_STATS == "inconsistent":
            return b"conn_alloc=2\nconn_established=2\nconn_close=0\nconn_destroy=3\n"
        if INCOMPLETE_CONN_STATS == "truncated":
            return b"conn_alloc=2\nconn_established=2\nconn_close=0\nconn_destroy=0\n" + b" " * (4 * 1024 * 1024)
        # 键名严格取自 daemon writePipelineField：幽灵键（conn_alloc_fail /
        # accept_claim / accept_complete / accept_publish_via_connected / dispatch_* /
        # rx_batch_*）daemon 从不输出，这里也不伪造，否则 CLI 的跨仓差集门禁会失真。
        return (
            "rx_packets=1000\n"
            "rx_ipv4=1000\n"
            "rx_tcp=1000\n"
            "tcp_syn=40\n"
            "listener_match=40\n"
            "socket_create=40\n"
            "accept_ready_drained=40\n"
            "accept_completion_pushed=40\n"
            "accept_ipc_pop=40\n"
            "accept_publish=38\n"
            "accept_consume=38\n"
            "connected_drained=38\n"
            "conn_alloc=40\n"
            "conn_established=38\n"
            "conn_close=32\n"
            "conn_destroy=30\n"
            "ctrl_accept_received=38\n"
            "ctrl_accept_processed=37\n"
            "ctrl_accept_failed=1\n"
            "ctrl_accept_would_block=0\n"
            "ctrl_accept_bad_fd=0\n"
            "ctrl_accept_stale_generation=0\n"
            "ctrl_accept_listener_not_found=0\n"
            "ctrl_accept_other=0\n"
            "ctrl_close_received=32\n"
            "ctrl_close_processed=30\n"
            "shm_push_ok=880\n"
            "shm_push_fail=0\n"
            "completion_push_ok=850\n"
            "completion_push_full=0\n"
            "delivery_batch_calls=120\n"
            "delivery_batch_items=880\n"
            "delivery_batch_max=16\n"
            "delivery_retry_items=0\n"
            "delivery_pending_items=4\n"
            "execution_typed=880\n"
            # 协议层丢弃细分：daemon 由 writePipelineField 输出在 show pipeline（不在 show drop）
            "app_runtime_drop_unsupported_proto=0\n"
            "app_runtime_drop_invalid_frame=1\n"
            "app_runtime_drop_checksum_fail=0\n"
            "app_runtime_drop_tx_queue_full=1\n"
            "app_runtime_listener_misses=0\n"
            "app_runtime_drop_udp_deliver=0\n"
            "app_runtime_worker_rounds=4000\n"
            "tx_enqueue=900\n"
            "tx_alloc=900\n"
            "tx_submit=900\n"
            "cq_completion=850\n"
            "tx_recycled=850\n"
            "tx_free=850\n"
            "tx_invalid=0\n"
            "tx_ring_full=0\n"
            "rx_recycled=1000\n"
        ).encode()
    if c == "show batch":
        return b"avg_batch=16\np95_batch=32\nmax_batch=64\nsamples=120\n"
    if c == "show wakeup":
        return b"poll_calls=5000\npoll_wake_count=4200\nempty_wakeup_count=800\nfutex_wake_count=0\n"
    if c == "show drop":
        # 键逐个取自 writeDropText：drop_total = rx_drop + tx_drop + errors（与 daemon 聚合口径一致）。
        # 旧 fixture 缺 errors=/event_queue_depth=（drop 视图的“硬件错误”行因此一直跑 n/a 分支），
        # 又把 app_runtime_* 塞进 show drop（daemon 从不如是下发，它们在 show pipeline）。
        return (
            "drop_total=3\n"
            "rx_drop=1\n"
            "tx_drop=2\n"
            "errors=0\n"
            "event_queue_depth=4\n"
            "event_queue_drop=1\n"
            "rx_queue_drop=1\n"
        ).encode()
    # 独立 *-json：与 all-json 共用构造器（键集合与嵌套形态都取自 daemon 的 write*JsonBody）
    json_bodies = {
        "show flow-json": flow_json_body(1000, 900),
        "show batch-json": batch_json_body(),
        "show wakeup-json": wakeup_json_body(),
        "show drop-json": drop_json_body(),
        "show tx-json": tx_json_body(900),
        "show pipeline-json": pipeline_json_body(1000, 900),
        "show capacity-json": capacity_json_body(),
    }
    if c in json_bodies:
        return json_reply(c, (json.dumps(json_bodies[c]) + "\n").encode())
    return b""


def main() -> None:
    global TICK
    if os.path.exists(SOCK):
        os.unlink(SOCK)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(SOCK)
    srv.listen(64)
    print("READY", flush=True)
    try:
        while True:
            conn, _ = srv.accept()
            data = b""
            while not data.endswith(b"\n"):
                chunk = conn.recv(4096)
                if not chunk:
                    break
                data += chunk
            TICK += 1
            payload = respond(data, TICK)
            if payload:
                try:
                    conn.sendall(payload)
                except BrokenPipeError:
                    pass
            try:
                conn.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            conn.close()
    finally:
        srv.close()
        if os.path.exists(SOCK):
            os.unlink(SOCK)


if __name__ == "__main__":
    main()
