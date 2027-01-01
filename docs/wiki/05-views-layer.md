# 05 视图层（views）

[← 返回 Wiki 首页](Home.md)

## 1. 组织方式：façade + 拆分模块

`src/views.zig` 是**纯 re-export 入口**（façade）：main.zig 通过 `views.renderTop(...)` 等
访问所有视图函数，无需感知内部拆分。子模块位于 `src/views/`（共 25 个 `.zig`，含 `common*`/`json_envelope`/`view_format`/`query_transport`/`latency_*` 等共享与工具模块）：

- `common.zig`（1647 行）—— 全部视图的共享层，视图模块开头普遍以
  `const queryUds = common.queryUds;` 的 re-export 别名方式使用；
- 16 个视图实现模块（每个对应一个或一组子命令）；
- `views.zig` 末尾的 test 聚合块把每个子模块拉进 `zig build test`
  （Zig 惰性编译：不聚合就不会实例化，格式串 comptime 错误会漏网）。

**依赖纪律**：视图层只依赖 `output.zig` / `format.zig` / `views/common.zig`
（部分引 `thresholds.zig`、`shm_stats.zig`），**不直接依赖上游 abi 类型**——
它们只解析 daemon `show *` 的文本/JSON。跨仓协议结构只在入口层取用。

## 2. common.zig：共享层核心机制

| 机制 | 符号 | 要点 |
|------|------|------|
| 查询与健康度 | `queryUds` / `queryUdsMulti` / `QueryHealth` / `queryHealth` / `resetQueryHealth` | 每次查询按结果记账：`ok/failed/truncated/empty/not_ready/unknown_cmd`；main 收尾据此定退出码（0/2/3） |
| 回复定性 | `classifyDaemonReply` / `DaemonReplyKind` | daemon 回复先分 `telemetry / runtime_not_ready / unknown_command` 三类，横幅绝不当遥测喂解析器（fail-closed 的根基） |
| 成因分类 | `classifyUnreachable` | 「不可达」成因优先级判定，`-j` 的 `reason` 与人读文案同源（见 [06](06-output-json-contract.md)） |
| 查询缓存 | `enableQueryCache` / `resetQueryCache` | 同一轮内同命令复用响应；`--watch` 每轮开始即重置，不复用陈数据 |
| 实例身份 | `InstanceIdentity` / `setInstanceSock` / `probeInstanceIdentity` | `-j` 输出必须能溯源到具体 daemon（`sock/pid/kernel/backend/zero_copy/daemon_version/mgmt_schema/schema_match`）；文本模式也探测，用于发现跨仓 MgmtSchema 漂移。未探测成功时字段为 null，**不得臆造** |
| JSON 信封 | `printJsonEnvelope` / `printJsonUnreachable` / `prettyPrintJson` / `setPrettyJson` | `zlstack.cli/v1` 信封组装；data 段校验可嵌入性，分配失败整封回落编译期字面量 |
| 文本解析 | `extractJsonInt/Float/Field/Pops` / `jsonEscapeCopy/Alloc` | 手写的轻量 JSON 取值工具（避免视图层引重依赖）；转义放不下即返回 null，不返回"合法形状的错误数据" |
| 环容量 | `queryRingCapacities` / `RingCapacities` | 阈值按 daemon 下发容量换算百分比；容量未知即不可判定 |
| 采样模式 | `setSampleMode` / `queryRoundAllFailed` / `currentMilliTimestamp` | watch 轮次标记 `watch/Ns`；全失败轮触发套接字缓存失效 |

## 3. 各视图模块速览

### 分类视图

| 模块 | 子命令 | 数据源与实现要点 |
|------|--------|------------------|
| `top.zig` (451) | `top` | 全景看板：11 个数据源聚合（info/listeners/stats/queue/batch/drop/pipeline/capacity/tx/stage/prometheus），部分源失败走 rc=3；`jsonSection` 组装 `-j` |
| `nic.zig` (413) | `flow`/`nic` | 网卡物理吞吐、AF_XDP 环槽位水线（`queryRingCapacities`）、EWMA 自适应批处理、轮询唤醒；文本用 `stats/queue/batch/wakeup/drop`，`-j` 用 `*-json` 四源。golden 锁定健康/单源降级/全源不可达三态 |
| `latency.zig` (616) | `latency` | **口径经过惨痛修正**：分位数唯一实时出处是 `show prometheus` 的 `zlstack_latency_{count,avg_us,p50_us,p90_us,p99_us,p999_us,max_us}{stage=".."}`（daemon `mgmt_writer.writePrometheusText`）；`show stage-json` 是平铺累计计数器、**永不含 p50/p99**，只用来区分「直方图未启用」与「确实没有流量」；两者都失败才读离线文件（`--latency-file`/`ZLSTACK_LATENCY_FILE`，默认 `/tmp/zlstack_latency.json`）。历史错误口径：把 stage-json 当 `{"handler":{"p50":..}}` 解析——那份形态 daemon 从不输出，mock 用同一份伪造形态自证清白，门禁全绿而真 daemon 上是零行空表 |
| `pipeline.zig` (103) | `pipeline` | SPSC 流水线与 Shard 多队列分流；解析 `show pipeline-json` |
| `tx.zig` (109) | `tx` | TX 发送引擎、类型化描述符吞吐、UMEM lend 借出；lend 键缺失（旧 daemon）时显式标注未下发，不伪造数值 |
| `drop.zig` (100) | `drop` | 丢包归因诊断树（驱动/校验/溢出/路由），`drop`+`pipeline` 双源 |
| `capacity.zig` (81) | `capacity` | 8 级流水线容量利用率与首要瓶颈，解析 `show capacity-json` |
| `ss.zig` (673) | `ss` | 监听端口 + 活跃套接字表（`listeners`+`sockets`）；`SsSelector`（limit/state/sort）在 CLI 侧过滤排序，daemon 不下推条件；**过滤命中 0 行显式说明**；`--sort` 键白名单在 main 层前置裁决 |
| `workers.zig` (304) | `workers`/`sw` | 解析 `show workers` 文本表（SHARD/QUEUE/LOAD/RX_PKTS/TX_PKTS）；daemon 无 workers-json，`-j` 由本视图把同一张表结构化（键名固定，golden 逐行锁定）；解析失败的行直接丢弃，绝不把表头/半行当数据 |
| `io_plane.zig` (230) | `io-plane` | `show io-plane` 文本表 + `-j` 时 `io-plane-json` 直通；回答"数据面装配起来没有"：queue 物理 owner、flow/listener 路由、`failure_reason` 非 none——历史缺陷是把"未装配"渲染成 0 值并通过（伪健康） |

### 增强诊断视图

| 模块 | 子命令 | 要点 |
|------|--------|------|
| `conn_stats.zig` (425) | `conn-stats` | 连接生命周期（alloc/close/destroy/live），源 `show pipeline`；golden 逐行锁定（曾因同一条 print 复用格式化缓冲把 1200 显示成 9400） |
| `ring_depth.zig` (443) | `ring-depth` | 硬件环 + SPSC lane + 投递队列深度与背压判定，源 `show queue`（容量未知不可判定的纪律来自本视图） |
| `bpf_state.zig` (247) | `bpf-state` | **两条独立数据源分开定性**：内核侧 pinned map（`/sys/fs/bpf/...`，与 daemon 死活无关）+ daemon 遥测（`show info` 后端 / `show queue` 水位）；daemon 不可达时不得渲染成"环为空 / XSK 未工作" |
| `cc_stats.zig` (460) | `cc-stats` | `show pipeline`（TX buffer 生命周期）+ `show tx`（Lend 仲裁）；daemon 侧无 lend_hit/spill 计数，**零拷贝命中率一律标注不可计算**，禁止 0 值伪健康 |

### 工作流与工具视图

| 模块 | 子命令 | 要点 |
|------|--------|------|
| `diag.zig` (817) | `diag-latency` / `diag-drop` / `diag-capacity` | 联合定位工作流。2026-10 重构四条纪律：① 所有信号 `?u64`，"没采到"≠"采到 0"（旧实现空响应读成全零后输出 "Zero Drop Verified (Healthy)" 置信度 0.99，是比崩溃更贵的假结论）；② 阈值全来自 `thresholds.zig`，容量未下发时降级保守口径并显式标注；③ 置信度由实际参与判定的信号数推导，不写死 0.94/0.98；④ `next_command` 只允许真实存在的子命令或仓内真实脚本路径 |
| `doctor.zig` (338) | `doctor` | 只读自检，输出 pass/warn/fail 三档：FAIL 计入查询健康度（rc=3/2），WARN 仅提示不改退出码（如 stats.bin 缺失只影响 `--verify-shm` 能力）。检查项：UDS 可达性与成因（`daemon_reachable` 用 classifyUnreachable 点名）、daemon 身份、`stats.bin` 版本头（走 `shm_stats.parse`，unknown 输出 SKIP）、延迟采样文件 |
| `main.zig::executeMirror` | `mirror` | **唯一未落在 views/ 的视图**：它要改 daemon 状态（`mirror status/on/off`，`on` 后接任意参数拼进命令），所以需要直接持有 `client.Client`。控制面已通、镜像数据面（TAP/PCAP）仍待 daemon 落地。三重 fail-closed：连接失败 rc=2；命令拼装超 256 字节拒绝执行 rc=4；改状态后 daemon 未回显确认则 **rc=3 并明确输出“未确认已生效”**（不假装成功） |

## 4. 视图编写的公共契约

1. **签名模式**：`pub fn renderXxx(allocator, sock_path, is_json, ...) !void`；
   由 `dispatchCommand` 的 switch 调用。
2. **文本/JSON 双分支**：文本走 `format` + `out.print`；JSON 一律走
   `printJsonEnvelope(view_name, data)`，data 段必须可嵌入（daemon 直通型视图最易把
   文本当结构体递进来——信封层有 `isEmbeddableJson` 兜底成 `{"error":"invalid_data_payload"}`）。
3. **不可达分支**：`queryUds` 返回 null 时用 `printJsonUnreachable` /
   `warnDaemonUnreachable`，并让健康度记账驱动退出码；**任何键取不到都不能渲染成 0**。
4. **格式串纪律**：同一条 `out.print` 里不得两次传同一格式化缓冲区
   （`&buf` 复用会被后写者覆写前切片；`check_render_alias.py` 静态门禁，区分槽位下标
   `&na[0]` vs `&na[5]` 合法）。
5. **Unicode 符号**：渲染处直接写 UTF-8 符号即可，ASCII 转码由 `output.zig` 唯一出口收口；
   进度条另在绘制处（`format.renderBar`）切 `#`/`-`。

## 相关页面

- 查询失败后的机读表达：[06 输出与 JSON 契约](06-output-json-contract.md)
- 各视图的真实渲染片段：[09 输出样例集](09-output-samples.md)
- 视图的 golden/冒烟测试：[07 测试与 CI 门禁](07-testing-ci.md)
- 新增一个视图的完整改动面：[11 开发者指南](11-developer-guide.md)
- 阈值与容量判定：[03 核心模块 · thresholds](03-core-modules.md#thresholdszig--健康判定阈值)
