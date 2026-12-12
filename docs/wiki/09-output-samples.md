# 09 输出样例集

[← 返回 Wiki 首页](Home.md)

本页收录 zlstack-cli 在**真实进程 + 真实 UDS** 上的输出样例，用于校对集成方解析逻辑与
新人建立"正常长什么样"的直觉。

> 样例来源：`scripts/mock_daemon.py` 回放（键集与字段形态取自 zlstack 真实
> `mgmt_server`/`mgmt_writer` 输出）+ 真实二进制渲染。
> 终端宽度不足时，长行会在**显示层**折行（浏览器/编辑器里看到的断字是排版结果，
> 文件内容本身不含额外空格）；复制样例做基线比对时以实际输出为准。

## 1. 全景看板 `top`（不可达时的 fail-closed 形态）

```text
  [1. 运行时拓扑与内核旁路架构]
  [✗ DATA SOURCE UNAVAILABLE] 无法从 zlstackd 获取 show info 遥测（套接字: /tmp/nonexistent-wiki.sock；不可达，或该命令返回空响应）
    诊断: 套接字文件不存在（daemon 未启动或路径配置不一致）（errno=2）——以下数值均不可信

  后端驱动: unavailable   连接状态: Daemon Offline or Initializing
  契约身份: daemon_version=unpublished mgmt_schema=- (daemon 未声明)

  [2. 网卡物理吞吐与 AF_XDP 硬件内存环]
  [✗] 数据源不可达: show stats, show queue, show batch —— 本节对应读数 0 是占位值，不代表实测

  物理接收: n/a        帧 (n/a       )   RX Ring水线: n/a      (待内核处理槽位)
  ...
  [?] 无法判定：show capacity 数据源不可达
----------------------------------------
错误: daemon 不可达（12 个查询全部失败），退出码 2——套接字文件不存在（daemon 未启动或路径配置不一致）（errno=2）
```

要点：每个受影响的**小节**都独立标注"本节对应读数 0 是占位值"；末行 stderr 汇总带
查询总数与 errno 成因；rc=2。

## 2. `workers` / `sw` — 分流均衡透视

```text
  SHARD  QUEUE      LOAD       RX_FRAMES    TX_FRAMES   负载占比
  0      0       90000     120000      118000      [████████████████████] 100.0%
  1      1       30000     40000       39000       [██████░░░░░░░░░░░░░░]  33.3%
  2      2       0         0           0           [░░░░░░░░░░░░░░░░░░░░]   0.0%
  3      3       45000     60000       58000       [██████████░░░░░░░░░░]  50.0%

  shard 数: 4   总负载: 165000   最热: 90000   最冷: 0   均值: 41250.0
  偏斜度: 118.2% (最热 shard 相对均值)
  [!] 分流偏斜：最热 shard 负载超过均值 2 倍。复核 RSS 队列数/网卡多队列启用与 Toeplitz key；
      单流压测场景建议按 IP→端口固定映射发压（同流必须落同一 RX queue，不得改时间轮询）。
  [!] 存在空转 shard（load=0）：该队列未收到 steering 流量，检查 XDP redirect map 与 queue 绑定
```

## 3. `drop` — 丢包归因诊断树（健康数据态）

```text
  [⚠ 诊断结论: 存在丢包，正在展开精确归因树 - WARNING]

  [丢包归因全景树 (Drop Attribution Tree)]
  ├─ 1. 网卡硬件驱动层 (Physical / Driver Layer)
  │  ├─ 驱动丢包 (rx_drop):          1
  │  ├─ 发送非法 (tx_drop):          2
  │  └─ 硬件错误 (errors):           0
  │
  ├─ 2. 协议栈解析与校验层 (Stack Protocol / Checksum Layer)
  │  ├─ 不支持协议 (unsupported):    0
  │  ├─ 畸形数据帧 (invalid_frame):  1
  │  └─ 校验和校验失败 (checksum):   0
  │
  ├─ 3. 队列与缓冲溢出层 (Queue Depth & Buffer Overflow Layer)
  │  ├─ 事件队列溢出 (event_drop):   1
  │  ├─ 接收环满溢出 (rx_queue_drop):1
  │  └─ 发送队列满 (tx_queue_full):  1
  │
  └─ 4. 路由与监听器匹配层 (Route & Listener Lookup Layer)
     ├─ 监听器未命中 (listener_miss):0
     └─ UDP分发丢包 (udp_deliver):   0
```

## 4. `latency` — 逐阶段微秒分位数

```text
  数据来源: 实时 UDS（show prometheus 的 zlstack_latency_*{stage=..} 直方图导出 ）

  PIPELINE STAGE     SAMPLES    AVG        P50        P90        P99        P99.9      MAX
  ================================================================================================
  accept             120        15.0 us    12.0 us    25.0 us    60.0 us    90.0 us    120.0 us    TCP 握手接入 (accept)
  parse              1200       4.3 us     3.1 us     8.0 us     20.0 us    41.0 us    88.0 us     请求解析 (parse)
  handler            1150       8.4 us     7.2 us     11.5 us    22.1 us    45.0 us    120.0 us    业务处理 (handler)
  tx_send            900        6.1 us     5.0 us     9.4 us     18.8 us    33.0 us    70.0 us     TX 发送 (tx_send)
  未列出的阶段 = 该阶段零样本（daemon 只导出 count>0 的阶段）
```

## 5. `flow` / `nic` — 物理吞吐与环水线

```text
【1. 物理网卡端口收发吞吐 (Physical Ingress / Egress)】
  → 物理接收 (RX): 1000         报文  |  62.5 KiB      |  错误计数: 0
  → 物理发送 (TX): 900          报文  |  56.3 KiB      |  网卡驱动丢包: 1 (队列满 1)

【2. AF_XDP UMEM 内存环实时槽位水线 (Ring Occupancy)】
  (容量来源: daemon show queue 实时下发 RX=2048 TX=2048 Fill=4096 Comp=4096)
  → RX Ring (接收报文环):       512    槽位  [█████░░░░░░░░░░░░░░░]  25.0%
  → TX Ring (发送排队环):       100    槽位  [░░░░░░░░░░░░░░░░░░░░]   4.9%
  → Fill Ring (填充空闲环):     128    槽位  [░░░░░░░░░░░░░░░░░░░░]   3.1%
  → Completion Ring (发送完成): 64     槽位  [░░░░░░░░░░░░░░░░░░░░]   1.6%
  → Mirror Ring (镜像旁路环):   7      槽位
  → Free Ring (内存复用环):     3072   槽位

【3. 自适应动态批处理算法 (Adaptive EWMA Batching)】
  • 平均批大小 (Avg Batch):    16 报文/批
  • P95分位批 (P95 Batch):     32 报文/批
  • 历史峰值批 (Max Batch):    64 报文/批
```

## 6. `tx` — 零拷贝与 UMEM lend 水位

```text
【2. 内存复制与零拷贝消除】
  → 传统复制调用次数:   0 次
  → 传统复制字节数:     0 字节
  → 报文长度区间分布:   <=64B: 0 | 65-128B: 0 | 129-512B: 0 | >512B: 0

【4. UMEM Lend 水位仲裁（零拷贝/拷贝自适应）】
  • 当前发送模式:       zero_copy (UMEM direct write)   仲裁器: active
  • 借出池水线:         1200 / 2048 块 (58.6% 空闲)
  • 迟滞阈值:           high=1536 low=512 (free>=high 零拷贝, free<=low 拷贝)
  • 水位切换次数:       3 (迟滞有效性: 越少越稳)
```

## 7. `capacity` — 8 级流水线与首要瓶颈

```text
  PIPELINE STAGE       METRICS (Arr/s, Proc/s, Util%, Queue Depth, Wait, Svc)
  ------------------------------------------------------------------------------------------
  • accept_ingress[arr=1000.0/s proc=1000.0/s util=12% d[p50=2 p90=8 max=16] w=5us svc=12us bp=0]
  ...
  • af_xdp_rx[arr=12000.0/s proc=11000.0/s util=91% d[p50=40 p90=96 max=128] w=30us svc=45us bp=2]
  ...
  >>> 最终研判: system_capacity=11000 rps
  • bottleneck~af_xdp_rx(util=91%) [当前观测利用率最高阶段，多瓶颈时非唯一主要原因]
```

## 8. `pipeline` — SPSC 与流转链

```text
【1. SPSC 16 通道共享内存队列调度统计】
  • 业务推进条目 (execution_typed):  880
  • 调度轮数 (Schedule Rounds):   4000
  • 驱动推进执行 (Worker Drives): n/a(未下发)
  • 协议所有权匹配 (Queue Match): [?] daemon 未下发该计数器

【3. 端到端协议栈流转计数器链 (Pipeline Step Flow)】
  [物理接收]  rx_packets:       1000
     ↓
  [握手建立]  conn_established: 38 (ctrl_accept_processed: 37)
     ↓
  [业务推进]  execution_typed:  880 (delivery_batch_items: 880)
     ↓
  [发送排队]  tx_enqueue:       900 (tx_alloc: 900)
     ↓
  [硬件发送]  tx_submit:        900
     ↓
  [完成回收]  cq_completion:    850 (tx_free: 850)
```

## 9. `conn-stats` — 生命周期与健康 gate

```text
[1. 连接生命周期 (ALLOC -> ESTABLISHED -> CLOSE -> DESTROY)]
  Alloc: 40   Establish: 38   Close: 32   Destroy: 30
  注：daemon 管理面不输出 alloc 失败计数，此处不推定"分配零失败"
  Live (alloc-destroy):       10   Established Live: 6   Close Pending GC: 2

[5. 健康判定]
  生效阈值（ZLSTACK_CLI_THRESHOLDS 可覆盖）: live_warn=50000 pending_warn=100
  [✓ HEALTHY] 连接生命周期正常，无异常积压或丢包
```

## 10. `ss` — 监听器与套接字表

```text
【1. 用户态监听端口 (Listeners)】
ID,WORKER,PORT,ACTIVE,ZLINK_BOUND,BACKEND_BOUND,XSKMAP_READY,INGRESS_READY,LAST_ERROR
1,0,8080,true,true,true,true,true,-
2,1,8081,false,true,true,true,true,-

【2. 活跃 TCP 会话与连接状态 (Active Connections)】
Netid  State      Recv-Q Send-Q Local Address:Port               Peer Address:Port                Tag
tcp    LISTEN     0      0      10.0.0.1:8080              *:*                   app-a
tcp    ESTAB      0      0      10.0.0.1:8080              10.9.9.9:55555        app-a
```

过滤命中 0 行（**rc 仍为 0**）：

```text
  [过滤] state=CLOSE_WAIT 命中 0 / 原始 2 行，本次显示 0 行
  [!] 过滤后无命中行（daemon 侧确实没有该状态的连接；不等于数据源失败）
```

## 11. `ring-depth` / `bpf-state` / `io-plane` / `doctor`

```text
# ring-depth
  (容量来源: daemon show queue RX=2048 TX=2048 Fill=4096 Comp=4096)
  RX Ring (接收环):          512    槽位  [█████░░░░░░░░░░░░░░░]  25.0%
[4. 背压与健康判定]
  生效阈值（ZLSTACK_CLI_THRESHOLDS 可覆盖）: ring_warn=50% ring_sat=85% lane_warn=50% spsc_delivery_warn=256
  [✓ HEALTHY] 全部环形缓冲区水位正常，无背压

# bpf-state
  活动后端: af_xdp
  XDP 程序挂载: ATTACHED (通过 pinned map 检测，目录 /sys/fs/bpf/zlstack)
  EXISTS xdp_ports              XDP Redirect Map (端口->队列映射)  /sys/fs/bpf/zlstack/xdp_ports
  EXISTS xsks_map               XSKMAP (XDP Socket 描述符注册)  /sys/fs/bpf/zlstack/xsks_map

# io-plane
  运行状态:   running
  队列数:     6   运行时数: 6
  flow 路由:  12   listener 路由: 4
  物理 owner: q0/owner1,q1/owner2
  失败原因:   none
  [✓] IO 平面装配完整：owner 已绑定且路由非空

# doctor
  [✓] uds_path           /tmp/wiki-mock.sock：存在
  [✓] daemon_reachable   show info 返回 242 字节
  [✓] daemon_identity    kernel=6.14.0-verify pid=4321 zero_copy=true
  [✓] stats_bin          /var/run/zlstack/stats.bin 版本头 v1（快照 40 字节，读取 1320 字节）
  [✓] latency_file       /tmp/zlstack_latency.json 可读
  [✓] color_env          NO_COLOR=unset TERM=dumb=no

  结果: 6 pass / 0 warn / 0 fail
```

## 12. JSON 信封（`-j`）真实样例

```json
{"schema":"zlstack.cli/v1","command":"workers","sample_mode":"instant","truncated":false,
 "instance":{"sock":"/tmp/wiki-mock.sock","pid":4321,"kernel":"6.14.0-verify","backend":"af_xdp",
 "zero_copy":true,"daemon_version":"0.0.0-mock","mgmt_schema":"zlstack.mgmt/v1","schema_match":true},
 "ts_ms":1793333972260,
 "data":{"shards":[{"worker":0,"queue":0,"load":90000,"rx_frames":120000,"tx_frames":118000}, ...],
 "shard_count":4,"total_load":165000,"max_load":90000,"min_load":0,"mean_load":41250.0,
 "skew_pct":118.2,"imbalanced":true,"idle_shard":true}}
```

（为可读性折行；实际输出为单行。）常用 jq：

```bash
zlstack-cli -j workers | jq '.data.shard_count, .data.skew_pct'
zlstack-cli -j all     | jq -r '.data.views | keys[]'
zlstack-cli -j top     | jq '.instance'
```

### 12.1 第二类信封：`stats --verify-shm`

```text
  • UDS 瞬时指标:  rx=1000       tx=900        rx_bytes=64000      tx_bytes=57600      errors=0
  • SHM 统计快照:  rx=67730      tx=37518      rx_bytes=5357474    tx_bytes=3310334    errors=0
  • SHM 文件:      /var/run/zlstack/stats.bin（格式: versioned，version=1，读取 1320 字节）
  • 采样一致性:    稳定（两次 UDS 快照相同，可比口径）
  • 每字段容差:    1.00%（--drift-tolerance 可覆盖）

  字段                   UDS             SHM    偏差   结论
  rx_packets              1000           67730    98.52%   超差
  tx_packets               900           37518    97.60%   超差
  rx_bytes               64000         5357474    98.81%   超差
  tx_bytes               57600         3310334    98.26%   超差
  errors                     0               0     0.00%   OK

  [⚠ WARN] 字段 rx_packets 偏差 > 1.00%，请排查采样时钟差或字段定义

rc=3
```

> 本样是 **mock daemon 的 UDS 计数**与本机 `stats.bin`（另一个 daemon 实例写的）对账，
> 两者本就不同源，所以必然 drift——它展示的是“对不上”长什么样，不是现场故障。
> 真机上 5 项均 ≤ 容差时为 `[✓ PASS]`；找不到文件时为 SKIP（见 [10](10-troubleshooting.md)）。

## 13. `all -j` 聚合的 12 个视图键（实测）

```text
['schema','command','sample_mode','truncated','instance','ts_ms','data']
data.views keys:
  top, nic, pipeline, latency, tx, drop, capacity, ss, conn-stats, ring-depth, bpf-state, cc-stats
```

注意：`workers`、`io-plane` **不在** `all` 聚合内（需单独调用）。

## 14. `--watch-diff` 增量输出（MOCK_STEP 驱动）

```text
[watch-diff] 第 1 轮：全量快照作为基线（下一轮起只打印变化项）
{"schema_version":1,"view":"all","data":{"flow":{...},"queue":{...}, ...}}

[watch-diff] 第 2 轮增量（间隔 1s，仅列变化项；Δ 为与上一轮的差值）
  ▲ data.flow.ingress_packets                    Δ20  (1080 → 1100; 20.0/s)
  ▲ data.flow.egress_packets                     Δ20  (980 → 1000; 20.0/s)
  ▲ data.tx.tx_packets                           Δ20  (980 → 1000; 20.0/s)
  ▲ data.pipeline.rx_packets                     Δ20  (1080 → 1100; 20.0/s)
  ▲ data.pipeline.tx_enqueue                     Δ20  (980 → 1000; 20.0/s)
  ▲ data.pipeline.tx_submit                      Δ20  (980 → 1000; 20.0/s)
  持平 102 项；非数值字段 17 项不参与增量
```

首轮是基线、不吃增量；字符串/null 字段只计数不参与比对（`非数值字段 N 项不参与增量`）。

## 15. 降级（单数据源失效）与未就绪

```text
# MOCK_FAIL_CMDS="show_queue,show_batch" → flow：rc=3
  [数据源] 不可达: show queue, show batch —— 对应字段显示 n/a（不是 0）
  [✗] show queue 数据源不可达：以下槽位读数 0 是占位值，不代表真实水位
  (daemon 未下发环容量：仅显示占用槽位绝对值，不渲染百分比)
  → RX Ring (接收报文环):       0      槽位  容量未知（daemon 未下发 capacity）
  • 平均批大小 (Avg Batch):    n/a 报文/批
警告: 3/6 个遥测查询失败，部分视图数据不可信（退出码 3）
```

```text
# MOCK_NOT_READY=1 → 任意 show 视图：daemon 可达但 runtime 未初始化
[i] daemon 已连接但 runtime 未初始化（等待第一个 App 注册）：实例身份、契约 schema 与多数 show 视图本轮都读不到；这是「还没有数据」而不是「数据为 0」
  [✗ DATA SOURCE UNAVAILABLE] ...
    诊断: 无错误（errno=0）——以下数值均不可信
    成因: daemon 已连接但 runtime 未初始化（2 次）——zlstackd 已起、第一个 App 尚未注册；
          这是「没有数据」而不是「数据为 0」，等应用拉起后重试
  [?] 诊断结论: 无法判定 —— show drop 数据源不可达（这不是零丢包）
```

要点：连接层 errno=0，成因必须由回复分类给出（`classifyUnreachable`）——只看 errno
会印出"无错误"这种自相矛盾的结论。

## 16. 用法错误（rc=4）

```text
$ zlstack-cli top --limit 5
错误: --limit/--state/--sort 仅适用于 ss 子命令（当前: top）
rc=4

$ zlstack-cli top --watch-diff
错误: --watch-diff 必须配合 --watch 使用
rc=4
```

## 相关页面

- 契约细节（7 键、reason、errno）：[06 输出与 JSON 契约](06-output-json-contract.md)
- 按现象排查：[10 故障排查手册](10-troubleshooting.md)
