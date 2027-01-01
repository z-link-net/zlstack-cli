# 03 核心模块详解

[← 返回 Wiki 首页](Home.md)

按依赖顺序逐模块剖析。每个模块给出：职责边界、关键 API/数据结构、必须知道的设计纪律。

## 目录

- [main.zig — 入口与全局编排](#mainzig--入口与全局编排)
- [client.zig — UDS 通信与 errno 归因](#clientzig--uds-通信与-errno-归因)
- [output.zig — 统一输出通道](#outputzig--统一输出通道)
- [format.zig — 格式化与终端渲染](#formatzig--格式化与终端渲染)
- [views.zig + views/ — 视图层](#viewszig--views-视图层)（详见 [05 视图层](05-views-layer.md)）
- [thresholds.zig — 健康判定阈值](#thresholdszig--健康判定阈值)
- [shm_stats.zig — stats.bin 布局镜像](#shm_statszig--statsbin-布局镜像)
- [dump_parser.zig — 黑匣子解析器](#dump_parserzig--黑匣子解析器)
- [watch_diff.zig — 增量引擎](#watch_diffzig--增量引擎)
- [version.zig — 版本单源](#versionzig--版本单源)

---

## main.zig — 入口与全局编排

**1174 行，唯一的 `pub fn main`。** 职责：参数解析、分发路由、watch 循环、
`--output`/`--raw`/`--pager`/`stats`/`all`/`mirror`/`log-level`/`sysctl`/`completion` 等入口级执行、退出码计算。
命令表与帮助文本已外移到 `command_table.zig` / `completions.zig`。

### 关键结构

| 符号 | 作用 |
|------|------|
| `DEFAULT_SOCK_PATH` = `abi.contract.paths.mgmt`（单一默认路径） | 未显式 `-s` 时只用该路径；不再维护候选列表 |
| `RuntimeOpts` | 全部全局选项的解析结果（含 ss 过滤三件套、watch、output、pager 等） |
| `Handler`（enum，25 个分支） | 子命令处理分支标识，与 `COMMANDS` 一一对应；dispatch 的 switch 穷举 enum |
| `CommandSpec` / `COMMANDS`（25 条，定义在 `command_table.zig`） | 子命令元信息表：`name`/`alias`/`raw`/`handler`/`group`/`summary`/`args_hint`，USAGE、补全、raw 映射、分发覆盖率的**单一来源** |
| `CommandGroup`（panorama/deep/workflow/utility）+ `GROUPS` | 帮助文本与补全的分组标题（标题原文只出现一次） |
| `DAEMON_COMMANDS`（44 条白名单，定义在 `command_table.zig`） | daemon 侧真实存在的命令；`--raw` 映射与新增视图必须指向白名单内命令 |
| `EXIT_OK=0 / EXIT_USAGE=4 / EXIT_DAEMON_UNREACHABLE=2 / EXIT_DEGRADED=3` | 退出码契约常量 |
| `USAGE_HEAD` / `USAGE_TAIL` / `USAGE_FALLBACK` / `usage_text` | 帮助文本三段式：选项段手工维护（与 COMMANDS 不重叠），子命令段由表生成，分配失败退回静态文本 |
| `resolveSockPath` / `looksLikeMgmtPlane` | 套接字路径解析：显式 `-s` 严格使用不回退；默认候选探测「连上且确实是管理面」（`show info` 含 MgmtSchema/Kernel/Pid 任一），进程级缓存 |
| `dispatchCommand` | 每轮先 `resetQueryHealth`+`resetQueryCache`+`enableQueryCache`+`probeInstanceIdentity`，然后 `--raw` 直通或 `switch (handler)` |
| `dispatchWithPager` / `runPager` | `--pager` 仅文本模式启用（JSON/重定向/非 TTY 自动忽略）；捕获全文→交给 `$PAGER`（默认 `less -R`，PAGER 多参数不丢弃）；分页期间临时忽略 SIGPIPE、结束后恢复原处置 |
| `renderWatchDiff` | 捕获本轮 JSON → `extractEnvelopeDataAlloc` 剥信封 → 只把 `data` 段喂增量引擎（信封里的 ts_ms 每轮都变，进增量表就是固定噪声）；捕获为空/拆包失败**不喂空对象**，保留旧基线 |
| `executeStats` + `isStatsSubArg` + `parseDriftTolerance` + `executeVerifyShm` + `probeShmStats` | `stats`/`metrics`：prometheus 文本导出；`--verify-shm` 与 `stats.bin` 交叉对账（默认容差 1.00%，非法取值告警后按默认）；`-j` 时原始文本以转义 `raw` 字段携带 |
| `executeAll` | fail-closed 前置探测（`show info` 连不上直接 `daemon_unreachable` + rc=2），成功则遍历全部视图；`all -j` 输出单文档（`data.views` 聚合） |
| `executeRaw` / `executeMirror` / `executeLogLevel` | raw 直通映射；mirror 占位（status/on/off）；log-level 白名单（err/warn/info/debug）——daemon 对不认识的级别也回显成功，所以必须 CLI 侧先 fail-closed 校验 |
| `openOutputFile` + `needsOverwriteProtection` | `--output` 覆盖保护：**先不带 TRUNC 打开、再对已打开 fd 做 statx(AT_EMPTY_PATH)**，判定对象就是真正要写的 inode，消除 TOCTOU；非空常规文件需 `--force`；`/dev/null`、FIFO 等特殊目标不受约束 |
| `installStopHandlers` / `g_signal_received` / `sleepSeconds` | watch 模式 SIGINT/SIGTERM 优雅退出；Ctrl+C 视为运维主动停止，不算失败（rc=0） |

### 设计纪律

- 错误一律归一到契约退出码：`main` 里 `runMain(err)` 逃逸 → rc=3，脚本不会拿到语义不明的 1。
- 选项作用域**当场裁决，绝不静默忽略**：`--count` 必配 `--watch`；`--watch-diff` 必配
  `--watch` **且** `-j`；`--limit/--state/--sort` 仅 `ss`；`--sort` 键白名单
  （退化成原序会被读成"已按积压排序"）；`stats` 未知子参数（`--verify-shmm` 拼错一个字母
  就退化成"没做对账但看起来做了"）。
- 跨仓协议结构只在入口层取（`abi.mgmt_proto`）；视图层不碰上游类型。

## client.zig — UDS 通信与 errno 归因

只用 `std.os.linux.*` 裸 syscall 的 UDS 客户端。

| 符号 | 作用 |
|------|------|
| `DEFAULT_TIMEOUT_MS=3000` / `MIN=100` / `MAX=300_000` | 超时上下限：低于 100ms 易在慢 daemon 上误判不可达；高于 300s 防脚本永久挂起 |
| `MAX_RESP_CAP = 4MiB` | 响应体上限，超出即停读并置 truncated（不静默丢尾部） |
| `Session`（`last_errno`/`last_path`/`truncated`） | 连接侧调用态收口：建连入口 `resetSession()` 清空；errno 与路径**成对记录**（`setLastErrnoAt`），避免"新 errno + 旧路径"的错归因 |
| `describeErrno` / `describeFileErrno` | socket 口径与文件口径分开——用 socket 文案报"打开输出文件失败"会说成"daemon 未启动" |
| `Client.connect` | 严格模式：只连给定路径，失败即报错（显式 `-s` 必须用它，禁止静默 fallback） |
| `Client.connectAny` | 候选顺序探测；保留真实 errno→error 映射（ENOENT/EACCES/ECONNREFUSED 运维含义不同）；`sun_path` 108 字节上限前置检查 |
| `Client.sendCommand` | 发送 `cmd\n`，循环 read 到 EOF（daemon 半关闭定界）；`error.TimedOut`（零字节+SO_RCVTIMEO 到期）、已读到数据但未等到 EOF 时**返回已读内容不谎报完整**；总体预算 = timeout×8（clamp [10s, 300s]） |
| `syscallErrno` | **全文件唯一 errno 判定入口**（见下） |
| `Client.writeAll` | EAGAIN → poll 等待可写（带预算，不忙等）；零字节推进直接报错防死循环 |

### 核心坑位（写代码前必读）

`std.os.linux` 返回值是 `usize`，错误编码为 `2^64-|errno|`：

- `rc < 0` **恒假**——旧实现在 EAGAIN 分支把编码值当字节数累加 → 无符号回绕 → 切片越界
  panic（rc=134）。单测 `"client: errno 解包不会把编码错误值当字节数"` 专门锁这条。
- 失败返回的 `fd_rc` 绝不可直接 `@intCast(i32)`（integer cast overflow panic）——先判错再取 fd。
- 超时保留**毫秒**精度（旧实现整除为秒，`--timeout 500` 被放大成 1s）。

## output.zig — 统一输出通道

输出契约（P0）：数据 → fd1（可 `--output` 重定向），诊断 → fd2（不污染管道与文件）。

| 符号 | 作用 |
|------|------|
| `setFd` / `fd` / `isTty` | 数据通道管理；颜色自动探测以此 fd 为准 |
| `writeRaw` / `print` / `err` / `writeErr` | 格式化出口；`print` 走数据通道，`err` 走诊断通道 |
| `beginCapture` / `endCapture` | 内存捕获模式：支撑 `all -j` 聚合、`--watch-diff`、`--pager` 三个场景 |
| `setAsciiMode` / `isAsciiMode` | `--ascii` 转码收口点：状态与绘制符号 `→ ↓ ✓ ✗ ⚠ ━ │ ├ └ ─ █ ░ Δ` 分别写成 ``-> v OK X ! = \| + ` - # - D``；转码只在**输出唯一出口**发生，渲染逻辑与列宽计算不受影响，中文标签逐字节原样保留 |
| `quarantineStderr` / `restoreStderr` | 测试专用：负向用例真的会往 stderr 写告警，而 zig test runner 会把子进程 stderr 透出并追打 `failed command:`，把绿色门禁弄得满屏像挂了——负向用例必须配对隔离（详见 [07 测试](07-testing-ci.md)） |
| `writeAllFd` | EINTR 重试、EAGAIN poll 等待（预算 2s）、EPIPE 等立即返回；必须先过 `errno()` 再把 rc 当已写字节数 |

## format.zig — 格式化与终端渲染

| 符号 | 作用 |
|------|------|
| `configureColor(ColorMode, output_is_tty)` | auto：非 TTY/`NO_COLOR`/`TERM=dumb` → 关；`CLICOLOR_FORCE≠0` → 开。always/never 强制。探测对象是数据输出 fd |
| `AnsiCode` / `ansi(code)` | 运行时颜色函数：`--no-color` 时返回空串（不是编译期常量，保证动态关闭） |
| `formatBytes` / `formatCount` / `formatUs` | 单位换算（就地写入调用方缓冲区并返回切片）——**同一条输出调用里复用同一缓冲区是历史 bug（1200 显示成 9400），由 `check_render_alias.py` 静态门禁封杀** |
| `BAR_WIDTH_WIDE=20` / `BAR_WIDTH_NARROW=16` / `renderBar` | 进度条；`setAsciiBarMode(true)` 时填充/空白切到 `#`/`-` |
| `parseKvIntOpt` / `parseKvInt` | daemon `k=v` 文本解析；**缺失返回 0**，因此 fail-closed 路径（对账、lend）必须用 `parseKvIntOpt` 判存在性，不能用缺省 0 伪造数值 |

## views.zig + views/ — 视图层

`views.zig` 是 re-export façade：main.zig 通过它访问所有视图函数，无需感知内部拆分；
末尾的 test 聚合块把每个子模块拉进 `zig build test`。共享层 `views/common.zig`（1647 行）
提供：`queryUds`（含健康度记账与回复定性）、`QueryHealth`、`classifyDaemonReply`、
`InstanceIdentity`/`probeInstanceIdentity`、`printJsonEnvelope`/`printJsonUnreachable`、
JSON 提取工具（`extractJsonInt/Float/Field/Pops`）、`readFileAlloc`、查询缓存等。
完整视图清单与数据源矩阵见 [05 视图层](05-views-layer.md)。

## thresholds.zig — 健康判定阈值

**视图健康判定阈值的唯一定义处**（此前裸魔术数散落在 diag/cc-stats/conn-stats/format）。

- `Thresholds` 结构体：环占用 `ring_warn_pct=50`/`ring_saturation_pct=85`、
  `tx_backlog_warn_pct=25`、SPSC 兜底 `spsc_depth_warn=512` 等、连接
  `conn_live_elevated=10_000`/`conn_live_warn=50_000`、`tx_invalid_warn=100`、
  `lend_flapping_switches=1_000` ……每个阈值有名、有单位、有出处注释。
- 覆盖入口：环境变量 `ZLSTACK_CLI_THRESHOLDS="ring_warn_pct=60,tx_invalid_warn=200"`，
  由 `main.runMain` 在任何视图判定前 `applyEnvOverrides()`。
- 纪律：环/队列类阈值一律按 daemon 下发的容量换算**百分比**；**容量未知即不可判定**
  （`Level.unknown`，返回 null），绝不退化成 0 或 CLI 假设值。

## shm_stats.zig — stats.bin 布局镜像

stats.bin 文件布局在 CLI 侧的**唯一定义处**。上游权威定义是 zlstack 侧写入方
`src/observability/stats_reader.zig`；CLI 不能跨仓 import，因此保留一份带编译期
布局断言的镜像定义，由跨仓门禁 `check_cli_daemon_key_contract.py` 对账。

| 符号 | 作用 |
|------|------|
| `MAGIC = 0x5A4C5354`（'ZLST'） | 与 daemon `StatsFileHeader.magic` 同源（abi linkage 测试锁定） |
| `VERSION = 1` | 不认识的版本一律 unknown，不猜字段 |
| `FileHeader`（16B）/ `SnapshotPrefix`（5×u64=40B） | comptime 断言尺寸——布局即跨仓契约，尺寸变化在编译期失败而不是运行时读出错值 |
| `Format{versioned, legacy, unknown}` + `parse` | 纯函数解析（不做 IO）；`unknown` 时调用方必须输出 SKIP，不得渲染成全 0 |

## dump_parser.zig — 黑匣子解析器

`dump-parse <file>` 子命令的实现：解析离线崩溃飞行记录仪（FlightLog）二进制转储。

- 条目为 **32 字节定长 `FlightLogEntry`**（类型来自 `abi.mgmt_proto`，本模块是除 main 外
  唯一允许取上游类型的入口层）。
- `DumpArgs`/`parseDumpArgs`：参数解析与执行分离（旧实现把解析写在 noreturn 退出流程里，
  参数逻辑一行单测都写不了）。支持 `--filter`/`--conn`/`--since`/`--until`/`--last`/`--limit`。
- `KNOWN_EVENTS`（11 个事件名，与 `eventTypeName` 一一对应）：`rx_packet_in`、
  `tcp_syn_received`、`tcp_established`、`tcp_retrans_timeout`、`tcp_fast_retx`、
  `tcp_rst_sent`、`tcp_fin_received`、`spsc_ring_full`、`umem_exhausted`、
  `watchdog_softirq_starved`、`assertion_failed`。**拼错事件名当场用法错误**——
  否则运维得到"0 条命中"会误判"这类事件没发生"。
- `decodeDumpEntries`/`parseDumpEntries`：解码 + 过滤 + 时间窗；对**输出截断 / 尾部残片 /
  读取上限**显式告警。
- 退出码常量本地复制（`EXIT_USAGE=4`），避免与 main.zig 循环依赖。

## watch_diff.zig — 增量引擎

`--watch-diff`（必配 `--watch` 与 `-j`）的核心：把"每轮全量 JSON 糊屏幕、肉眼找差异"
变成"只列动了的字段"。两个纯函数支柱：

1. `flatten`：JSON → `点分路径 → f64` 叶子表（`data.hw_rings.tx`、`lanes[0].depth`）；
   字符串/null/超深（`MAX_DEPTH=32`）字段不参与增量、只计数（`skipped`）。
2. `diff`：与上一轮叶子表比对，产出变化条目（含 Δ 与每秒速率），显式报告
   **新出现/已消失**字段；`isAlarmField` 识别丢包类计数器，增长即告警。

`State.renderRound` 维护基线；每轮最多列 `WATCH_DIFF_LIMIT=40` 条（按 |Δ| 降序截断，
超出给计数）。关键纪律：首轮无基线绝不打印 `+0`；解析失败保留旧基线并说明，
不静默重置——否则下一轮会拿一份不存在的基线算增量。

## version.zig — 版本单源

```zig
pub const VERSION = "0.2.0";
```

与 `build.zig.zon` 的 `.version` 必须一致，由 `zig build check-version`
（grep 门禁，挂在 `test` step 上）强制校验；CI 单独跑一遍。升级版本时**两个文件同时改**。

---

## 相关页面

- 分发与选项作用域的行为细节：[04 子命令参考](04-subcommands.md)
- JSON 信封与降级契约：[06 输出与 JSON 契约](06-output-json-contract.md)
- 模块行为对应的真实输出：[09 输出样例集](09-output-samples.md)
- 各模块的测试挂载点：[07 测试与 CI 门禁](07-testing-ci.md)
