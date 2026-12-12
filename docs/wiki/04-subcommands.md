# 04 子命令参考

[← 返回 Wiki 首页](Home.md)

> 权威来源：`src/main.zig` 的 `COMMANDS` 表（子命令）、`USAGE_HEAD`（全局选项）、
> `DAEMON_COMMANDS`（daemon 命令白名单）。USAGE、shell 补全与本表同源，
> 不同源性由 `scripts/cli_e2e_mock.sh` 门禁校验（README 漏记一个选项就会红）。

```
zlstack-cli [全局选项] <子命令> [参数...]
```

## 1. 全局选项

| 选项 | 说明 |
|------|------|
| `-s, --sock <path>` | 管理 UDS 路径。**显式指定时严格使用该路径**（不可达即报错，绝不回退，避免连到错误实例输出错数据）；未指定时只用 `abi.contract.paths.mgmt` 一个默认路径，连上后还需 `show info` 中 `MgmtSchema`/`Kernel`/`Pid` 任一键确认确为管理面，否则判不可达（rc=2）；不再探测 `/tmp/zlstack.sock` 等候选路径 |
| `-j, --json` | `zlstack.cli/v1` 结构化 JSON 信封输出（`command`/`ts_ms`/`sample_mode`/`instance`/`data` 等 7 键）；数据源不可达时 `data` 为显式 `{"status":"daemon_unreachable",...}`，详见 [06 输出与 JSON 契约](06-output-json-contract.md) |
| `--pretty` | 配合 `-j` 缩进美化 JSON |
| `--color <auto\|always\|never>` / `--no-color` | 颜色策略，默认 `auto`（非 TTY / `NO_COLOR` / `TERM=dumb` 关闭，`CLICOLOR_FORCE` 强制） |
| `--ascii` | 非 UTF-8 终端/日志采集友好：状态与绘制符号转 ASCII（转码只发生在输出唯一出口 `src/output.zig`，中文标签原样保留） |
| `--watch <seconds>` | 持续监控模式，支持全部子命令；SIGINT/SIGTERM 优雅退出（不算失败，rc=0） |
| `--count <N>` | 配合 `--watch` 最多刷新 N 轮后退出；**单独使用判用法错误 4** |
| `--watch-diff` | 配合 `--watch` **且** `-j`：首轮全量建基线，次轮起只列变化字段（含 Δ 与每秒速率、新增/消失字段），丢包类计数器增长显式告警；缺任一判用法错误 4 |
| `--timeout <ms>` | UDS 命令超时（默认 5000ms；生效范围 clamp 到 100ms~300000ms，非法值即报错） |
| `--output <file>` | 数据通道重定向到文件（自动移除 ANSI 颜色码）。**默认拒绝截断已存在的非空文件**（等价 shell `noclobber`，且判定作用于已打开 fd，无 TOCTOU）；被拒时退出码 4 |
| `--force` / `-f` | 允许 `--output` 覆盖已存在的非空文件（防误删上一轮采样） |
| `--pager` / `--no-pager` | 文本输出经 `$PAGER`（默认 `less -R`）分页；JSON / 非 TTY / 重定向时自动忽略 |
| `--raw` | 直接输出 daemon 原始响应，不经渲染（按 `COMMANDS` 表 `raw` 字段映射） |
| `--limit <n>` | **仅 `ss`**：排序后只保留前 N 行（CLI 侧过滤，daemon 不下推条件）；用于其他子命令判用法错误 4 |
| `--state <state>` | **仅 `ss`**：按套接字状态过滤（如 `ESTAB` / `CLOSE_WAIT` / `LISTEN`） |
| `--sort <key>` | **仅 `ss`**：排序键白名单 `recvq \| sendq \| port \| state`；未知键当场报错 |
| `--latency-file <path>` | `latency` 的离线兜底采样文件（默认 `/tmp/zlstack_latency.json`）；实时直方图可得时完全不读 |
| `-h, --help` / `-v, --version` | 帮助 / 工具与 ABI 版本 |

**选项作用域纪律**：所有"仅某子命令"的选项用在别的子命令上都是**用法错误 4，不静默忽略**。

## 2. 退出码契约

| 码 | 含义 |
|----|------|
| `0` | 成功（全部遥测查询成功） |
| `2` | 数据源不可用：显式 `-s` 路径连不上，**或 daemon 可达但本次全部查询被拒/未就绪** |
| `3` | 部分视图降级（数据源/子命令缺失，输出已标注不可信，绝不渲染为健康零值） |
| `4` | 用法错误（未知参数、缺值、非法取值、选项组合违规、`--output` 目标非空且未 `--force` 等） |

## 3. 子命令总表（按 COMMANDS 分组）

### 分类诊断子命令（panorama）

| 子命令 | 别名 | 视图内容 | daemon 数据源（`--raw` 映射 / 实际查询） |
|--------|------|----------|------------------------------------------|
| `top` | — | 全景综合看板：架构/吞吐/RSS 分流/时延/丢包/饥饿违例/瓶颈 | 11 源：`info` `listeners` `stats` `queue` `batch` `drop` `pipeline` `capacity` `tx` `stage` `prometheus`（raw 映射 `show all-json`；部分失败走 rc=3） |
| `flow` | `nic` | 网卡物理吞吐与 AF_XDP 环槽位水线、UMEM 水位、自适应批处理、轮询唤醒画像 | 文本：`stats` `queue` `batch` `wakeup` `drop`；`-j`：`flow-json` `queue-json` `batch-json` `wakeup-json`（raw 映射 `show flow`） |
| `latency` | — | 微秒级端到端时延分位数 P50/P90/P99/P99.9/MAX（阶段集 = daemon `trace.zig` 的 15 个 Stage） | **唯一实时源：`show prometheus` 的 `zlstack_latency_*{{stage=".."}}` 直方图导出**；`show stage-json` 只作成因判据（它永不含分位数）；两者都拿不到才回退离线文件 |
| `pipeline` | — | 无锁 SPSC 共享内存流水线与 Shard 物理多队列分流均衡 | `show pipeline-json`（+ `/var/run/zlstack/app-runtime`） |
| `tx` | — | TX 发送引擎、类型化描述符吞吐、零拷贝内存消除分析（lend 水位） | `show tx-json` |
| `drop` | — | 全链路丢包精确归因诊断树（驱动/校验/溢出/路由四层） | `show drop-json` + `pipeline` |
| `capacity` | — | 8 级流水线阶段容量利用率与首要瓶颈分析 | `show capacity-json` |
| `ss` | — | 用户态监听端口与活跃套接字状态表（`--limit/--state/--sort`，过滤命中 0 行显式说明） | `listeners` + `sockets`（raw 映射 `show ss`） |
| `workers` | `sw` | Worker/Shard 分流均衡透视（偏斜与空转判定） | `show workers` |
| `io-plane` | — | IO 平面装配状态（队列 owner / flow-listener 路由 / `failure_reason`） | `show io-plane` |
| `stats` | `metrics` | Prometheus OpenMetrics 标准时序导出；子参数 `--verify-shm`（与 `stats.bin` 交叉对账）、`--drift-tolerance <pct>`（默认 1.00%，非法值告警后按默认）；未知子参数判用法错误 4 | `show prometheus` |
| `all` | — | 一键全量深度健康巡检（自动遍历全部视图；`all -j` 输出单文档 `data.views` 12 视图） | 上述全部（raw 映射 `show stats`） |
| `mirror` | — | 控制零拷贝报文镜像抓包（TAP 注入 / PCAP 滚动转储）；**当前为占位实现** | `mirror status\|on\|off` 控制协议 |
| `dump-parse <file>` | — | 解析离线崩溃黑匣子 FlightLog；`--filter/--conn/--since/--until/--last/--limit`，对截断/尾部残片/读取上限显式告警 | 离线文件解析（无 daemon 交互） |

### 增强深度诊断子命令（deep）

| 子命令 | 视图内容 | daemon 数据源 |
|--------|----------|---------------|
| `conn-stats` | 连接生命周期统计（alloc/close/destroy/live） | `show pipeline` |
| `ring-depth` | 环形缓冲区深度全景（硬件环 + SPSC lane + 背压判定） | `show queue` |
| `bpf-state` | BPF/XDP map 挂载状态（`xdp_ports` / `xsks_map`） | `show info` |
| `cc-stats` | 拥塞控制与 TX 引擎统计（ring 背压 / UMEM 水位仲裁） | `show tx` |

### 场景化一键联合诊断工作流（workflow）

| 子命令 | 定位场景 | 联合视图链 |
|--------|----------|------------|
| `diag-latency` | 延迟突增 | latency → pipeline → tx |
| `diag-drop` | 丢包归因与定位 | drop → ss → capacity |
| `diag-capacity` | 容量瓶颈 | capacity → pipeline → nic |

### 辅助命令（utility）

| 子命令 | 说明 |
|--------|------|
| `doctor` | 环境与连通性自检：UDS 可达性、daemon 身份（`show info`）、`stats.bin` 版本头、延迟采样文件 |
| `log-level <level>` | 动态调整 daemon 日志级别；白名单 `err\|warn\|info\|debug`（daemon 对不认识的级别也回显成功，故 CLI 侧先 fail-closed 校验） |
| `sysctl [list\|get\|set]` | 查询或调整 daemon 运行时参数；`runtime` 类可热改，`restart_required` 类需重启后生效（参数名与取值来自 `sysctl list` 的 daemon 回显） |
| `completion [bash\|zsh\|fish]` | 输出 shell 自动补全脚本（子命令清单与描述从 COMMANDS 表生成，纯客户端） |

## 4. daemon 命令白名单（DAEMON_COMMANDS）

CLI 侧 `--raw` 映射与新增视图必须指向 daemon 真实实现的命令
（与 zlstack `src/observability/mgmt_server.zig` 解析分支对齐）。历史上
`conn-stats`/`cc-stats` 曾映射到不存在的 `show conn-stats`/`show cc-stats`，
输出恒为 rc=2 且被错误的测试期望固化——白名单 + 覆盖率单测就是为堵这个坑：

```
show info | stats | trace | app-runtime[-json] | io-plane[-json] | workers | sw
show listeners | sockets | ss | flow | queue | batch | wakeup | drop | stage
show capacity | pipeline | tx | all-json | prometheus | metrics | mirror
show flow-json | queue-json | batch-json | wakeup-json | drop-json | stage-json
show tx-json | pipeline-json | capacity-json | all-json | lend-audit[-json]
mirror status | mirror on | mirror off
log set-level err|warn|info|debug
sysctl | sysctl list | sysctl get | sysctl set
```

## 5. 常用示例

```bash
zlstack-cli top                          # 全景看板
zlstack-cli top --watch 5 --count 12     # 每 5s 刷新、共 12 轮
zlstack-cli top --watch 5 -j --watch-diff  # 只看动了的字段（含速率与丢包告警）
zlstack-cli drop                         # 丢包归因诊断树
zlstack-cli all                          # 一键全量巡检报告
zlstack-cli stats | curl --data-binary @- http://pushgateway:9091/metrics/job/zlstack
zlstack-cli -s /var/run/zlstack-mgmt.sock ss --state ESTAB --sort sendq --limit 20
zlstack-cli dump-parse /var/log/zlstack/crash_flight_recorder.dump --filter tcp_retrans_timeout
zlstack-cli stats --verify-shm --drift-tolerance 0.5   # UDS 与 stats.bin 交叉对账
zlstack-cli -s /tmp/other.sock tx        # 旧 daemon 缺 lend 遥测：rc=3 且显式标注，不伪造数值
zlstack-cli completion zsh > _zlstack-cli   # shell 补全
```

## 相关页面

- 每个视图的实现细节：[05 视图层（views）](05-views-layer.md)
- 降级/不可达的机读 `reason` 词汇表：[06 输出与 JSON 契约](06-output-json-contract.md)
- 每个子命令的真实输出片段：[09 输出样例集](09-output-samples.md)
- 命令报错/退出码不对时的排查路径：[10 故障排查手册](10-troubleshooting.md)
- 阈值与路径类环境变量：[12 环境变量与配置](12-env-config.md)
