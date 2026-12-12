# 06 输出与 JSON 契约

[← 返回 Wiki 首页](Home.md)

本页是脚本/监控集成方的权威契约说明。实现位置：`src/views/common.zig`（信封）、
`src/main.zig`（退出码）、`src/client.zig`（errno 归因）、`src/output.zig`（通道）。

## 1. 输出通道

| 通道 | fd | 内容 | 受什么影响 |
|------|----|------|------------|
| 数据通道 | 1（stdout） | 表格 / JSON / Prometheus 文本 | `--output` 重定向（自动去 ANSI）；`--pager` 捕获分页；`all -j`/`--watch-diff` 的 beginCapture |
| 诊断通道 | 2（stderr） | 错误、告警、watch 轮次提示 | 永远走 stderr，不得污染管道与重定向文件 |

## 2. `zlstack.cli/v1` JSON 信封（`-j`）

所有子命令的 `-j` 输出统一为**单行合法 JSON 信封，7 个契约键**：

```json
{
  "schema": "zlstack.cli/v1",
  "command": "top",
  "sample_mode": "instant",
  "truncated": false,
  "instance": {
    "sock": "/var/run/zlstack-mgmt.sock",
    "pid": 12345, "kernel": "...", "backend": "...", "zero_copy": true,
    "daemon_version": "...", "mgmt_schema": "...", "schema_match": true
  },
  "ts_ms": 1730000000123,
  "data": { "...视图各自的载荷..." }
}
```

组装规则（`printJsonEnvelope` / `buildEnvelope`）：

- `sample_mode`：单次运行 `instant`；watch 模式为 `watch/Ns`。
- `truncated`：本轮任一响应被 4MiB 上限/总预算截断即 `true`（数据不完整）。
- `instance`：由 `probeInstanceIdentity` 探测填充；**未探测成功时各字段为 null、
  `schema_match=false`，不得臆造身份**；未探测时不得谎报 schema 匹配。
- `data` 段可嵌入性校验：首个非空白字符必须是 `{` 或 `[`；非空但不可嵌入 →
  替换为 `{"error":"invalid_data_payload"}`；空 → `{}`。
  （daemon 直通型视图最容易把文本原样拼进信封，造成下游整条解析失败。）
- **半截 JSON 比没有 JSON 更坏**：任何一步分配失败，整封回落到编译期字面量
  `ALLOC_FAILED_ENVELOPE`（`command:"internal"`、`truncated:true`、
  `data:{"error":"alloc_failed"}`），保证输出行永远合法。
- `--pretty` 走 `prettyPrintJson`；美化失败时回落紧凑格式（不失败退出）。
- `all -j`：**单文档聚合**——信封的 `data.views` 下挂 12 个视图，整体是一份可解析文档。
  键名（实测，顺序不代表契约）：`top`、`nic`、`pipeline`、`latency`、`tx`、`drop`、`capacity`、
  `ss`、`conn-stats`、`ring-depth`、`bpf-state`、`cc-stats`。
  注意 `workers` 与 `io-plane` **不在聚合内**，需单独调用。
  （`--watch-diff` 的路径键（如 `data.flow.ingress_packets`）在 e2e 中锁定，改键名会让门禁变红。）
- `stats -j`：OpenMetrics 文本以转义后的 `data.raw` 字段携带
  （`{"format":"openmetrics_prometheus","raw":"..."}`；控制字符最坏 6 倍膨胀，故动态转义）。

## 3. 数据源不可达的信封形态

`queryUds` 拿不到数据时，`data` **不是空对象**而是显式错误信封
（`printJsonUnreachable`）：

```json
"data": {
  "status": "daemon_unreachable",
  "reason": "io_error",
  "errno": 111,
  "not_ready_queries": 0,
  "unknown_command_queries": 0
}
```

脚本**按码分支，不要解析中文文案**。`status` 恒为 `daemon_unreachable`（兼容既有消费方），
成因由 `reason` 表达。

## 4. `reason` 机读词汇表

各视图 `-j`（数据源不可用）：

| `reason` | 含义 | 典型处置 |
|----------|------|----------|
| `io_error` | 连不上或 IO 失败（含超时） | 看 `errno` 表（下节） |
| `daemon_runtime_not_initialized` | `zlstackd` 已起但第一个 App 尚未注册（窗口内多数 `show` 无数据，**不是数据为 0**） | 等应用拉起后重试，**别重启 daemon** |
| `unknown_command` | daemon 不承认该命令（旧 daemon / 命令漂移） | 升级 daemon |
| `truncated_response` | 响应超过读取预算或未完整返回 | 检查数据大小和响应时长 |
| `invalid_json_payload` | JSON 查询收到无法解析为 JSON 对象或数组的回复 | 检查 daemon 版本和原始回复 |
| `empty_response` | 可达但这条命令回空 | 不当成"实例已死" |

辅助计数：`errno`（失败时的连接层错误码）、`not_ready_queries`、
`unknown_command_queries` —— 用于区分「全挂」与「个别子命令挂」。

`latency -j`（实时分位数不可得时 `data.reason`）：

| `reason` | 含义 |
|----------|------|
| `source_unreachable` | `show prometheus` 问不到 |
| `daemon_runtime_not_initialized` | runtime 未就绪，导出里只有占位行 |
| `latency_histogram_disabled` | daemon 侧 trace SHM 未初始化，直方图不聚合 |
| `no_latency_metrics` | 导出里没有带标签的 latency 指标（daemon 早于该导出，而业务计数器已有值） |
| `no_latency_samples` | 无带标签 latency 指标且业务侧也无调用量（可能确实没流量） |

`latency -j` 走离线兜底时，必须同时携带 `data.realtime_reason` /
`realtime_reason_detail`（交代实时来源为何不可得）——否则 `count=0`
会被读成"全链路 0 延迟"。

成因判定优先级收口在 `common.classifyUnreachable`，依次检查未就绪横幅、未知命令、
响应截断、非法 JSON、连接层失败和空响应。**分类不止 errno**：daemon 可达但问不到这条命令时 errno 是 0，
只看 errno 会印出"无错误（errno=0）"这种自相矛盾的文案。

## 5. 不可达成因（errno 文案表）

「不可达」必须说清为什么不可达——下面四类的处置方向相反，笼统一句会把人推向"重启 daemon"：

| errno | 含义 | 该做什么 |
|-------|------|----------|
| `2` ENOENT | 套接字文件不存在 | daemon 未启动，或 `-s` 与 daemon 配置路径不一致 |
| `111` ECONNREFUSED | 文件在但无人监听 | 最常见于测试套件重跑后的孤儿 socket 文件；`zlstackd` 本体往往还活着（对比 `ss -xlnp` 监听 inode 与 `stat -c %i <path>`）。用 `-s` 指到真实路径，**不要先重启** |
| `13` EACCES | 权限不足 | root 或加入对应用户组 |
| `110` ETIMEDOUT / `11` EAGAIN | 读回超时 | 先 `--timeout 15000` 复测排除慢响应，再判 daemon 卡死 |

errno 只反映**最后一次** UDS 操作，因此 `latency` 对 `show prometheus`
取查询前后的健康度差值归因，避免把入口身份探测（`show info` / `version`）
的失败算到这次查询头上。

该文案出现在三处：视图自己的降级行、全失败时的 stderr 汇总行
（`错误: daemon 不可达（N 个查询全部失败），退出码 2——…（errno=N）`）、
以及 `[✗ DATA SOURCE UNAVAILABLE]` 诊断横幅；`doctor` 的 `daemon_reachable` 项也用它点名成因。

## 6. 退出码契约（脚本可依赖）

| 码 | 常量 | 触发条件 |
|----|------|----------|
| 0 | `EXIT_OK` | 全部遥测查询成功；watch 模式下 Ctrl+C/SIGTERM 主动停止也算正常 |
| 2 | `EXIT_DAEMON_UNREACHABLE` | 显式 `-s` 路径连不上，或**本次全部查询失败/被拒/未就绪**（两类都由 rc=2 表达，`-j` 里由 `reason` 区分） |
| 3 | `EXIT_DEGRADED` | 至少一个查询失败但并非全挂（部分视图降级，输出已标注不可信）；`runMain` 异常逃逸也归一到 3 |
| 4 | `EXIT_USAGE` | 用法错误全家：未知参数/缺值/非法取值、`--count` 或 `--watch-diff` 组合违规、`--limit/--state/--sort` 用于非 `ss`、`stats` 未知子参数、`--output` 目标是非空文件且未加 `--force`、裸调用（无子命令） |

`conn-stats -j` 必须取得有效的连接分配、建立、关闭和销毁计数才能输出
`data.conn_lifecycle.live`。缺失、无法解析或销毁计数超过分配计数时输出
`data.error = "invalid_telemetry"` 和 `data.field`，退出码为 3。

> rc=2 的口径必须包含「daemon 可达但全部查询被拒/未就绪」——只写"不可达"
> 会让调用方把「进程活着但没数据」误当成网络故障去重连。

## 7. 颜色 / ASCII / 分页的行为摘要

- `--color auto`（默认）针对**数据输出 fd** 探测：管道/文件 → 无色；
  `NO_COLOR` 置位 → 无色；`CLICOLOR_FORCE≠0` → 有色；`TERM=dumb` → 无色。
- `--ascii`：转码只在 `output.zig` 唯一出口发生；渲染逻辑与列宽计算不受影响；
  中文标签逐字节保留。符号映射见 [03 · output.zig](03-core-modules.md#outputzig--统一输出通道)。
- `--pager`：仅「文本模式 + 未重定向 + TTY」三条件齐备才启用；
  `$PAGER` 可带多参数，`less` 默认补 `-R`；分页器提前退出不杀 CLI（SIGPIPE 临时忽略后恢复）。

## 8. `stats --verify-shm -j` 的对账契约

```json
{"verify_shm":true,"status":"drift","verified":false,"drift_tolerance_pct":1.00,
 "max_drift_pct":98.81,"sample_stable":true,"shm_found":true,"shm_format":"versioned",
 "shm_path":"/var/run/zlstack/stats.bin",
 "uds":{"rx_packets":1000,"tx_packets":900,"rx_bytes":64000,"tx_bytes":57600,"errors":0},
 "shm":{"rx_packets":67730,...},
 "fields":[{"name":"rx_packets","uds":1000,"shm":67730,"drift_pct":98.52,"within_tolerance":false}, ...],
 "first_exceeding":"rx_packets"}
```

（`shm_format` 取值只有 `versioned` / `legacy` / `unknown`；`first_exceeding` 在无超差字段时为 `null`。）

`status` 是**唯一**应被脚本分支的字段：

| status | 含义 | 是否代表"数据可信" |
|--------|------|---------------------|
| `pass` | 5 项计数器偏差均 ≤ 容差 | 是 |
| `drift` | 至少一项超差 | 是（结论是"对不上"） |
| `inconclusive_sampling_moved` | 两次 UDS 快照不同 | **否**（结论不可采信） |
| `skipped_shm_missing` | 找不到 `stats.bin` | 否 |
| `skipped_format_unknown` | magic/version 不匹配 | 否 |
| `skipped_uds_fields_missing` | UDS 侧缺 rx/tx/rx_bytes/tx_bytes/errors | 否 |

裁决顺序固定为「有没有数据源 → 读不读得懂 → 采样稳不稳 → 数值比不比」；
除 `pass`/`drift` 外的四种都以非零码退出，**绝不伪造 PASS**。

## 相关页面

- 信封组装的实现：[03 核心模块 · main.zig / views common](03-core-modules.md)
- 降级三态的测试锁定：[07 测试与 CI 门禁](07-testing-ci.md)
- 各形态的真实输出片段：[09 输出样例集](09-output-samples.md)
- 按现象排查：[10 故障排查手册](10-troubleshooting.md)
