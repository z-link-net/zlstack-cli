# zlstack-cli

> **完整文档**：[docs/INDEX.md](docs/INDEX.md) — 架构设计、子命令参考、JSON/退出码契约、
> 真实输出样例、故障排查、开发指南与环境变量全表。

> 状态：CURRENT（2026-12-11 源码核查）。`src/` 47 个 `.zig`、14,784 行；顶层测试 177 项命名
>
> - 2 项匿名（静态声明数）；`COMMANDS` 25 条、`DAEMON_COMMANDS` 44 条；Wiki 17 页。

**zlstack-cli** 是 [zlstack](../zlstack) 用户态网络栈的命令行运维与诊断工具。它通过管理 UDS（Unix Domain Socket）连接常驻运行的 `zlstackd`，以文本与 JSON 两种形式读取数据面遥测（吞吐、时延分位数、丢包归因、容量、套接字表），补充 `ip` / `ss` / `ethtool` 等内核视角工具无法观测的用户态数据面结构。

## 🎯 项目定位

zlstack 采用**用户态常驻服务架构**：`zlstackd` 统一拥有 AF_XDP queues / XSK / UMEM / rings，数据面保持固定 CPU ownership 与 zero-copy，每个 App 通过 SHM + 专用 ABI 交互。传统内核工具无法观测这些用户态数据面结构，因此需要一套**面向 zlstack 内部数据面语义**的运维视图。

zlstack-cli 的定位是 **zlstack 数据面的观测与巡检入口**：

- **分类视图**：覆盖全局拓扑、物理吞吐、RSS 分流、SPSC 流水线、时延分位数、TX 零拷贝、丢包归因、容量模型、套接字状态等 8 大分类视图。
- **零侵入**：只读为主，通过管理 UDS 拉取遥测快照，不影响数据面 hot path。
- **诊断导向**：丢包归因诊断树、8 级流水线容量模型与瓶颈结论。
- **可脚本化**：支持 Prometheus OpenMetrics 指标导出与 `-j/--json` 输出开关，错误以结构化 `reason` 枚举码给出（见下文机读错误口径）。

## 🏗️ 架构位置

```
┌────────────────────────────────────────────────────────────┐
│  应用层  zlwebserver / 任意 App（SHM + zlstack ABI）        │
└──────────────────────────────┬─────────────────────────────┘
┌──────────────────────────────▼─────────────────────────────┐
│  运行时层  zlstackd（Global IO Plane / AppRuntime）         │
│  - AF_XDP queues / XSK / UMEM / rings（零拷贝数据面）        │
│  - SPSC 无锁共享内存流水线 + Worker Shard 分流               │
│  - 管理 UDS: /var/run/zlstack-mgmt.sock                     │
└──────────────────────────────┬─────────────────────────────┘
┌──────────────────────────────▼─────────────────────────────┐
│  协议层  zlink（TCP/UDP 状态机、SessionTable）              │
└─────────────────────────────────────────────────────────────┘
              │ 管理 UDS（遥测快照 / 控制指令）
┌─────────────▼───────────────────────────────────────────────┐
│  运维层  zlstack-cli（top/flow/latency/pipeline/tx/drop/...）│
└─────────────────────────────────────────────────────────────┘
```

- 项目依赖：`zlstack-abi`（`../zlstack-abi`，管理协议报头 / 元数据 / 二进制兼容契约）。
- 管理协议：`MgmtHeader` 16 字节定长对齐，文本命令与二进制快照类型并存（详见 `zlstack-abi/src/mgmt_proto.zig`）。
  魔数按协议分域（abi 的 F7 命名空间）：`ZLST`(0x5A4C5354) = IPC UDS 报文头与 `stats.bin` 文件头，
  `ZLSC`(0x5A4C5343) = App 控制环，`ZLMG`(0x5A4C4D47) = 管理/遥测协议报头。CLI 侧真正参与解析的是
  `stats.bin` 的 `ZLST`（`src/shm_stats.zig:MAGIC`，与 daemon `stats_reader.STATS_FILE_MAGIC` 同值），
  该跨仓字面量由 `zig build test` 的 abi linkage 用例锁定；`MGMT_MAGIC` 的具体取值两侧都不消费，故不在 CLI 里复写。

## 🚀 构建

前置要求：Zig 0.16.0-dev 或更高版本。

```bash
zig build                    # 构建 zlstack-cli 可执行文件（zig-out/bin/）
zig build -Doptimize=ReleaseFast
zig build test               # 运行单元测试
zig build run -- <参数>      # 直接运行
```

## 📖 用法

```
zlstack-cli [全局选项] <子命令> [参数...]
```

全局选项：

| 选项                                           | 说明                                                                                                                                                                                                                                                                                                          |
| ---------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| `-s, --sock <path>`                            | 指定管理 UDS 套接字路径。**显式指定时严格使用该路径**（不可达即报错，绝不回退，避免连到错误实例输出错数据）；未指定时只用 `abi.contract.paths.mgmt` 一个默认路径，连上后还需 `show info` 中的 `MgmtSchema`/`Kernel`/`Pid` 任一键确认确为管理面，否则判不可达（rc=2）；不再探测 `/tmp/zlstack.sock` 等候选路径 |
| `-j, --json`                                   | 以 `zlstack.cli/v1` 结构化 JSON 信封输出（带 `command`/`ts_ms`/`sample_mode`/`instance`/`data`）；`instance` 携带 `sock`/`pid`/`kernel`/`backend`/`zero_copy` 实例身份；数据源不可达时 `data` 为显式 `{"status":"daemon_unreachable",...}`                                                                    |
| `--pretty`                                     | 配合 `-j` 输出缩进美化 JSON                                                                                                                                                                                                                                                                                   |
| `--color <auto\|always\|never>` / `--no-color` | 颜色策略，默认 `auto`（遵循 `NO_COLOR` / `CLICOLOR_FORCE` / `TERM=dumb`）                                                                                                                                                                                                                                     |
| `--ascii`                                      | 面向非 UTF-8 终端 / 日志采集。转码只发生在**输出唯一出口**（`src/output.zig`），渲染逻辑与列宽计算不受影响：状态与绘制符号 `→ ↓ ✓ ✗ ⚠ ━ │ ├ └ ─ █ ░ Δ` 分别写成 ``-> v OK X ! =                                                                                                                               | + `- # - D``，中文标签逐字节原样保留；进度条另在绘制处切到`#`/`-`（填充/空白） |
| `--watch <seconds>`                            | 持续监控模式（支持全部子命令）                                                                                                                                                                                                                                                                                |
| `--count <N>`                                  | 配合 `--watch`，最多刷新 N 轮后退出；单独使用判为用法错误 4                                                                                                                                                                                                                                                   |
| `--watch-diff`                                 | 配合 `--watch` **且** `-j`：首轮输出全量快照建基线，次轮起只列相对上一轮变化的字段（含 Δ 与每秒速率、新增/消失字段），丢包类计数器增长会显式告警。缺 `--watch` 或缺 `-j` 都判为用法错误 4（文本表无法逐字段比对）                                                                                             |
| `--timeout <ms>`                               | UDS 命令超时（默认 5000ms，非法值即报错）                                                                                                                                                                                                                                                                     |
| `--output <file>`                              | 重定向到文件（自动移除 ANSI 颜色码）。**默认拒绝截断已存在的非空文件**（等价 shell `noclobber`），需配 `--force`；被拒时退出码 4                                                                                                                                                                              |
| `--force` / `-f`                               | 允许 `--output` 覆盖已存在的非空文件（防误删上一轮采样）                                                                                                                                                                                                                                                      |
| `--pager` / `--no-pager`                       | 文本输出经 `$PAGER`（默认 `less -R`）分页；JSON / 非 TTY / 重定向时自动忽略                                                                                                                                                                                                                                   |
| `--raw`                                        | 直接输出 daemon 原始响应（按 `COMMANDS` 表的 `raw` 映射，如 `--raw nic` → `show flow`、`--raw latency` → `show prometheus`）                                                                                                                                                                                  |
| `--limit <n>`                                  | **仅 `ss`**：排序后只保留前 N 行（CLI 侧过滤，daemon 不下推条件）。用于其他子命令判为用法错误 4，不静默忽略                                                                                                                                                                                                   |
| `--state <state>`                              | **仅 `ss`**：按套接字状态过滤（如 `ESTAB` / `CLOSE_WAIT` / `LISTEN`）                                                                                                                                                                                                                                         |
| `--sort <key>`                                 | **仅 `ss`**：排序键，白名单 `recvq \| sendq \| port \| state`；未知键当场报错（退化成原序会被读成「已按积压排序」）                                                                                                                                                                                           |
| `--latency-file <path>`                        | `latency` 的**离线兜底**采样文件（默认 `/tmp/zlstack_latency.json`，由 daemon `trace.zig:writeLatencyJson` 落盘）。实时直方图可得时完全不读它；不可得时才作为兜底来源，并在输出里标明来源与「实时直方图为何不可得」的成因码                                                                                   |
| `-h, --help`                                   | 显示帮助信息                                                                                                                                                                                                                                                                                                  |
| `-v, --version`                                | 显示工具与 ABI 版本                                                                                                                                                                                                                                                                                           |

退出码：

| 码  | 含义                                                                                                                                                                                 |
| --- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `0` | 成功（全部遥测查询成功）                                                                                                                                                             |
| `2` | 数据源不可用：显式 `-s` 路径连不上，**或 daemon 可达但本次全部查询被拒/未就绪**（后者 `-j` 的 `data.status` 仍为 `daemon_unreachable`，由 `reason` 区分成因）                        |
| `3` | 部分视图降级（数据源/子命令缺失，输出已标注不可信，绝不会渲染为健康零值）                                                                                                            |
| `4` | 用法错误（未知参数、缺值、非法取值、`--count`/`--watch-diff` 未配 `--watch`、`--limit/--state/--sort` 用于非 `ss`、`stats` 的未知子参数、`--output` 目标是非空文件且未加 `--force`） |

### 机读错误口径（`reason` 词汇表）

降级/不可达时 `data` 不是空对象，而是带枚举码的错误信封，脚本按码分支、不要解析中文文案：

| 出处                             | 字段                                                           | 取值                                                      | 含义                                                                                 |
| -------------------------------- | -------------------------------------------------------------- | --------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| 各视图 `-j`（数据源不可用）      | `data.status`                                                  | `daemon_unreachable`                                      | 常量，兼容既有消费方                                                                 |
| 同上                             | `data.reason`                                                  | `io_error`                                                | 连不上或 IO 失败（含超时）                                                           |
|                                  |                                                                | `daemon_runtime_not_initialized`                          | `zlstackd` 已起但第一个 App 尚未注册（该窗口内多数 `show` 无数据，**不是数据为 0**） |
|                                  |                                                                | `unknown_command`                                         | daemon 不承认该命令（旧 daemon / 命令漂移）                                          |
|                                  |                                                                | `empty_response`                                          | 可达但这条命令回空                                                                   |
| 同上                             | `data.errno` / `not_ready_queries` / `unknown_command_queries` | 整数                                                      | 失败计数与 errno，用于区分「全挂」与「个别子命令挂」                                 |
| `latency -j`（实时分位数不可得） | `data.reason`                                                  | `source_unreachable`                                      | `show prometheus` 问不到                                                             |
|                                  |                                                                | `daemon_runtime_not_initialized`                          | runtime 未就绪，导出里只有占位行                                                     |
|                                  |                                                                | `latency_histogram_disabled`                              | daemon 侧 trace SHM 未初始化，直方图不聚合                                           |
|                                  |                                                                | `no_latency_metrics`                                      | 导出里没有带标签的 latency 指标（daemon 版本早于该导出，而业务计数器已有值）         |
|                                  |                                                                | `no_latency_samples`                                      | 没有带标签的 latency 指标且业务侧也无调用量（可能确实没流量）                        |
| `latency -j`（走离线兜底时）     | `data.realtime_reason` / `realtime_reason_detail`              | 同上码 + 人读说明（`source_unreachable` 时带 errno 文案） | 兜底快照必须同时交代实时来源为何不可得，否则 `count=0` 会被读成「全链路 0 延迟」     |

### 不可达成因（errno 文案）

「不可达」必须说清为什么不可达——下面四类的处置方向相反，笼统一句会把人推向「重启 daemon」：

| errno                         | 含义                 | 该做什么                                                                                                                                                                      |
| ----------------------------- | -------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `2` ENOENT                    | 套接字文件不存在     | daemon 未启动，或 `-s` 与 daemon 配置的路径不一致                                                                                                                             |
| `111` ECONNREFUSED            | **文件在但无人监听** | 最常见于测试套件重跑后留下的孤儿 socket 文件：`zlstackd` 本体往往还活着（对比 `ss -xlnp` 里监听项的 inode 与 `stat -c %i <path>` 的 inode）。用 `-s` 指到真实路径，不要先重启 |
| `13` EACCES                   | 权限不足             | 需 root 或加入对应用户组                                                                                                                                                      |
| `110` ETIMEDOUT / `11` EAGAIN | 读回超时             | 先 `--timeout 15000` 复测排除慢响应，再判 daemon 卡死                                                                                                                         |

分类不止 errno：daemon **可达但问不到**这条命令时 errno 是 0（旧版本 daemon 没有该导出、
或 runtime 尚未初始化），只看 errno 会印出「无错误（errno=0）」这种自相矛盾的文案。成因统一由
`common.classifyUnreachable` 判定（优先级从上到下），`-j` 信封的 `reason` 字段与人读文案同源：

| 成因                      | 机读 `reason`                    | 该做什么                                                       |
| ------------------------- | -------------------------------- | -------------------------------------------------------------- |
| daemon 回未就绪横幅       | `daemon_runtime_not_initialized` | 进程活着、第一个 App 尚未注册：等应用拉起后重试，别重启 daemon |
| daemon 不承认这条命令     | `unknown_command`                | 多为 daemon 早于该导出（版本落后于 CLI）：升级 daemon          |
| 连接层失败                | `io_error`                       | 回看上面 errno 表                                              |
| daemon 可达但这条命令回空 | `empty_response`                 | 该命令在当前 daemon 上无内容，不当成「已死」                   |

> errno 只反映**最后一次** UDS 操作，因此 `latency` 对 `show prometheus` 取查询前后的健康度
> 差值来归因，避免把入口身份探测（`show info` / `version`）的失败算到这一次查询头上。

该文案出现在三处：视图自己的降级行（如 `分位数不可得: show prometheus 问不到：…（errno=111）`）、
全失败时的 stderr 汇总行（`错误: daemon 不可达（N 个查询全部失败），退出码 2——…（errno=N）`），
以及 `[✗ DATA SOURCE UNAVAILABLE]` 诊断横幅；`doctor` 的 `daemon_reachable` 项也用它点名成因。

子命令：

| 子命令                                         | 分类视图                                                                                                                                                                                                   | 数据来源（UDS show 命令）                                                                                                                                                                                                                                                                                                           |
| ---------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `top`                                          | 全景综合看板（全局拓扑 / 吞吐 / RSS / 时延 / 零丢包 / 饥饿违例 / 瓶颈）                                                                                                                                    | `info`, `listeners`, `stats`, `queue`, `batch`, `drop`, `pipeline`, `capacity`, `tx`, `stage`, `prometheus`（11 源，部分失败走 rc=3）                                                                                                                                                                                               |
| `flow`, `nic`                                  | 网卡物理吞吐与 AF_XDP 环槽位水线、自适应批处理、轮询唤醒画像                                                                                                                                               | 文本：`stats`, `queue`, `batch`, `wakeup`, `drop`；`-j`：`flow-json`, `queue-json`, `batch-json`, `wakeup-json`                                                                                                                                                                                                                     |
| `latency`                                      | 微秒级端到端时延分位数（P50/P90/P99/P99.9/MAX）                                                                                                                                                            | **`show prometheus` 的 `zlstack_latency_*{{stage=".."}}` 直方图导出**——这是逐阶段分位数的唯一实时出处（daemon `mgmt_writer.writePrometheusText`）；`show stage-json` 只作成因判据（它永不含分位数）；两者都拿不到时才回退离线文件 `/tmp/zlstack_latency.json`。阶段集 = daemon `trace.zig` 的 15 个 `Stage`；`count=0` 的阶段不导出 |
| `pipeline`                                     | 无锁 SPSC 共享内存流水线与 Shard 物理多队列分流均衡                                                                                                                                                        | `pipeline`, `/var/run/zlstack/app-runtime`                                                                                                                                                                                                                                                                                          |
| `tx`                                           | TX 发送引擎、类型化描述符吞吐、零拷贝内存消除分析                                                                                                                                                          | `tx`                                                                                                                                                                                                                                                                                                                                |
| `drop`                                         | 全链路丢包精确归因诊断树（驱动 / 校验 / 溢出 / 路由四层）                                                                                                                                                  | `drop`, `pipeline`                                                                                                                                                                                                                                                                                                                  |
| `capacity`                                     | 8 级流水线容量利用率与首要瓶颈分析                                                                                                                                                                         | `capacity`                                                                                                                                                                                                                                                                                                                          |
| `ss`                                           | 用户态监听端口与活跃套接字状态表（支持 `--limit`/`--state`/`--sort`，过滤命中 0 行会显式说明）                                                                                                             | `listeners`, `sockets`                                                                                                                                                                                                                                                                                                              |
| `workers`, `sw`                                | Worker/Shard 分流均衡透视（偏斜与空转判定）                                                                                                                                                                | `workers`                                                                                                                                                                                                                                                                                                                           |
| `io-plane`                                     | IO 平面装配状态（队列 owner / flow-listener 路由 / `failure_reason`）                                                                                                                                      | `io-plane`                                                                                                                                                                                                                                                                                                                          |
| `stats`, `metrics`                             | Prometheus OpenMetrics 标准时序导出。子参数：`--verify-shm`（与 `stats.bin` 共享内存交叉对账）、`--drift-tolerance <pct>`（偏差容差，默认 1.00%，不可解析/负值时告警并按默认值走）；未知子参数判用法错误 4 | `prometheus`                                                                                                                                                                                                                                                                                                                        |
| `all`                                          | 一键全量深度健康巡检（自动遍历全部分类视图输出巡检报告）                                                                                                                                                   | 上述全部                                                                                                                                                                                                                                                                                                                            |
| `mirror`                                       | 控制零拷贝报文镜像抓包（TAP 注入 / PCAP 滚动转储）                                                                                                                                                         | `mirror` 控制协议                                                                                                                                                                                                                                                                                                                   |
| `diag-latency` / `diag-drop` / `diag-capacity` | 场景化一键联合诊断工作流（latency→pipeline→tx / drop→ss→capacity / capacity→pipeline→nic）                                                                                                                 | 上述相关视图                                                                                                                                                                                                                                                                                                                        |
| `conn-stats`                                   | 连接生命周期统计（alloc/close/destroy/live）                                                                                                                                                               | `pipeline`                                                                                                                                                                                                                                                                                                                          |
| `ring-depth`                                   | 环形缓冲区深度全景（硬件环 + SPSC lane + 背压判定）                                                                                                                                                        | `queue`                                                                                                                                                                                                                                                                                                                             |
| `bpf-state`                                    | BPF/XDP map 挂载状态（`xdp_ports` / `xsks_map`）                                                                                                                                                           | `info`                                                                                                                                                                                                                                                                                                                              |
| `cc-stats`                                     | 拥塞控制与 TX 引擎统计（ring 背压 / UMEM 水位仲裁）                                                                                                                                                        | `tx`                                                                                                                                                                                                                                                                                                                                |
| `dump-parse <file>`                            | 解析离线崩溃飞行记录仪黑匣子快照；支持 `--filter`/`--conn`/`--since`/`--until`/`--last`/`--limit`，并对「输出截断 / 尾部残片 / 读取上限」显式告警                                                          | 离线文件解析                                                                                                                                                                                                                                                                                                                        |
| `doctor`                                       | 环境与连通性自检（UDS 可达性、daemon 身份、`stats.bin` 版本头、延迟采样文件）                                                                                                                              | 本地 + `show info`                                                                                                                                                                                                                                                                                                                  |
| `sysctl [list\|get\|set]`                      | 读取或动态调整 daemon 运行时参数；`runtime` 类可热改，`restart_required` 类需重启后生效                                                                                                                    | `sysctl list` / `sysctl get` / `sysctl set`                                                                                                                                                                                                                                                                                         |
| `completion [bash\|zsh\|fish]`                 | 输出对应 shell 的自动补全脚本                                                                                                                                                                              | 无（纯客户端）                                                                                                                                                                                                                                                                                                                      |

### 示例

```bash
# 全景综合看板（终端实时视图，自动分页）
zlstack-cli top

# 每 5 秒刷新一次、共 12 轮
zlstack-cli top --watch 5 --count 12

# 丢包归因诊断
zlstack-cli drop

# 一键全量健康巡检，生成巡检报告
zlstack-cli all

# 对接监控：输出 Prometheus 标准指标
zlstack-cli stats | curl --data-binary @- http://pushgateway:9091/metrics/job/zlstack

# 指定非默认管理套接字
zlstack-cli -s /var/run/zlstack-mgmt.sock top

# 复现“未知子命令/新版本字段缺失”场景：显式降级而非静默零值
zlstack-cli -s /tmp/other.sock tx   # 退出码 3，输出标注 lend 遥测未下发
```

## 🔌 管理协议命令面（zlstackd 侧）

`zlstackd` 管理 UDS 当前支持的 `show` 遥测命令：

```
show stats | trace | info | workers | sw
show listeners | sockets | ss [tag]
show flow | queue | batch | wakeup | drop | stage | capacity | pipeline | tx
show app-runtime [text|json] | app-runtime-json | io-plane [text|json] | io-plane-json
show prometheus | metrics
（均支持 -json 后缀的结构化输出）
log set-level err|warn|info|debug
```

## 🗺️ 项目方向（Roadmap）

### 当前状态

- ✅ 8 大分类视图渲染（top / flow / latency / pipeline / tx / drop / capacity / ss）与增强诊断视图（conn-stats / ring-depth / bpf-state / cc-stats）
- ✅ UDS 文本命令遥测拉取与 KV 解析（`show stats/queue/batch/wakeup/drop/pipeline/capacity/tx/prometheus/listeners/sockets`），**同时兼容 daemon 真实的 `Key: value`（`show info`）与 `k=v` 两种输出格式**
- ✅ Prometheus 指标导出、一键全量巡检（`all`）、ANSI 终端渲染与单位换算
- ✅ `-j/--json` 全分类视图结构化输出（`zlstack.cli/v1` 信封）；`stats --verify-shm` 与 `mirror` 均已支持 JSON
- ✅ **JSON 单文档聚合**：`all -j` 输出单个可解析文档（`data.views` 下 12 个视图），信封携带 `instance` 实例身份（`sock`/`pid`/`kernel`/`backend`/`zero_copy`）
- ✅ **fail-closed 安全语义**：数据源不可达时显式告警、JSON 输出 `daemon_unreachable` 状态、`stats`/`all` 等非零退出，绝不将采集失败渲染成健康零值（包括各视图 HEALTHY 判定 gate 与 `lend` 遥测缺失）
- ✅ `dump-parse`（黑匣子解析）已完整实现：32 字节定长 FlightLogEntry 解码、事件/连接过滤（`--filter`/`--conn`）、时间窗（`--since`/`--until`/`--last`）与条数上限（`--limit`），JSON 导出与表格渲染，并对截断/尾部残片/读取上限显式告警
- ✅ **交互与工程化**：`--pager`（`$PAGER`，默认 `less -R`）、`--watch`/`--count` 持续监控、统一退出码（0/2/3/4）、`doctor` 自检、`sysctl list|get|set` 运行时参数、`completion`（bash/zsh/fish）补全、CI（`zig fmt --check` + 版本单源校验 + 全量测试）
- ⚠️ `mirror`（镜像抓包控制）为占位实现，等待管理协议二进制消息落地

### 规划方向

1. **管理协议二进制化**：切换 `zlstack-abi` 中已定义的二进制消息类型（`req_sockets` / `req_workers_top` / `req_conntrack` / `req_mirror_control` / `req_trigger_dump`），以定长结构快照（`SocketSnapshotItem` / `ShardTopItem` / `ConntrackSummary`）替代文本解析，提升大规模连接下的拉取效率与字段完整性。
2. **镜像抓包与黑匣子落地**：打通 `mirror` 的 TAP 注入 / PCAP 滚动转储控制面，以及 `dump-parse` 对 16MB 崩溃飞行记录仪快照的离线解析还原（事件时间线 + 连接状态回放）。
3. **JSON 输出完备化**：已统一为 `zlstack.cli/v1` 单文档信封（含 `all` 聚合与 `instance` 身份）；后续为新增视图/字段保持同一契约并有覆盖测试守护。
4. **持续指标模式**：`--watch` / `--count` 轮询已落地；`--watch-diff`（需配 `-j`）已实现
   基线/增量两态输出：首轮全量快照建基线，次轮起只列变化项（含 Δ 与每秒速率、新/消失字段、
   丢包类计数器增长告警），实现在 `src/watch_diff.zig`。
5. **多实例管理**：支持同时连接多个 `zlstackd` 实例（多主机 / 多网卡），并提供跨实例聚合对比视图。

## 🧪 验证入口

改代码只需要记住这三条，CI 与本仓 `zlstack/scripts/gate/ci_gate.sh` 都跑同一份：

| 入口                        | 覆盖什么                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | 何时跑       |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------ |
| `zig build test`            | 单测 + 渲染 golden（`conn-stats`/`workers` 逐行锁定，`nic` 健康/单源降级/全源不可达三态锁定）+ 全视图文本/JSON 冒烟 + client↔UDS 替身契约                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          | 每次改动     |
| `zig build`                 | 可执行文件实例化：视图格式串的 comptime 错误只在这里暴露（`zig build test` 不编译未被 test 引用的函数）                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | 每次改动     |
| `./scripts/cli_e2e_mock.sh` | 真实进程 + 真实 UDS：退出码 0/2/3/4（不可达汇总行必须带 errno 成因）、JSON 信封 7 键、旧 daemon 降级、**daemon 回非 JSON 文本但不说 Unknown**（`EXPECT_TEXT_REPLY`：单源 `-j` 不得原样拼接）、单源失效点名与 n/a 不伪造（`MOCK_FAIL_CMDS`）、**daemon 可达但 runtime 未就绪**（`MOCK_NOT_READY`：伪健康拦截、prometheus 占位行、`latency` 递成因码而不是给一表 0）、**daemon 不认 `show prometheus`**（`EXPECT_NO_PROM`：连接层 errno=0 时成因取自回复分类，不得印出「无错误（errno=0）」）、**逐视图 \*-json 与 daemon 形态同形**（tx/pipeline/capacity/drop/flow/batch/wakeup 曾统一回 `{"mock":true}`：diag-latency/diag-capacity 的解析路径因此恒为 null，一串 n/a + INDETERMINATE 被固化成正常输出）、选项作用域裁决、ss 过滤计数、USAGE/补全/README 三者选项面同源（README 漏记一个选项就红）、`--watch-diff` 基线与增量（`MOCK_STEP`）、`--output` 覆盖保护 | 改行为契约时 |

静态门禁脚本：

- `scripts/check_render_alias.py`——禁止同一条输出调用复用格式化缓冲区（曾把 1200 显示成 9400）。
  槽位区分下标（`&na[0]` 与 `&na[5]` 不算复用），覆盖 `.print/.err/allocPrint/bufPrint`；
  `--self-test` 先验规则自身（扫描时默认前置执行，规则不可靠则直接红）。
- `scripts/mock_daemon.py` + `scripts/cli_e2e_mock.sh`——回放替身 daemon；键集与字段形态取自 zlstack 真实
  `mgmt_server`/`mgmt_writer` 输出，**不得在这里伪造 daemon 从不输出的键或形态**（写成表格形态会让
  容量/百分比分支从所有 mock 用例里消失），否则跨仓差集门禁会失真。
- 跨仓契约（在 zlstack 仓跑）：`python3 ../zlstack/scripts/gate/check_cli_daemon_key_contract.py`——CLI 解析的每个
  键必须在 daemon 侧有出处，并逐字段对账 `src/shm_stats.zig` 与 daemon 的 stats.bin 字节布局。

写用例的纪律（踩过坑的三条）：

- **测试里不要往 stderr 写非失败信息**。实测：`--listen=-` 模式下子进程的**任何** stderr 写入，都会让
  `zig build test` 在绿色门禁（RC=0、全部 pass）上打出 `+- run test w` / `failed command:` 的失败样式。
  需要走不可达/告警分支时先 `output.quarantineStderr()` + `defer output.restoreStderr()`；
  golden 的负向用例给 `compare(got, want, quiet=false)`（`std.testing` 的断言会在返回 error **之前**
  就把 diff 写进 stderr，拦不住）。
- **新断言先让它红**。用未含改动的二进制复跑一次：本仓曾有一条对 `drop -j` 的直通断言永远绿（mock 回的是
  `Unknown command`，在上层已被判成 null，被测分支根本不可达），补一个“回非 JSON 文本但不说 Unknown”
  的 mock 场景后才真红。
- **不在 CLI 侧复写上游没人消费的字面量**。只锁本仓真正消费的契约（结构体 `@sizeOf`、stats.bin 文件头魔数）；
  否则上游重命名一个无引用的常量会把 CLI 门禁拖红。

## 📄 许可证

Apache License 2.0
