# 13 常见问题 (FAQ)

[← 返回 Wiki 首页](Home.md)

按高频提问组织。每条给出结论 + 简要原因 + 指向详细文档的链接。

---

## 入门类

### Q1: zlstack-cli 和 `ss` / `ip` / `ethtool` 有什么区别？

zlstack-cli 专门面向 zlstack **用户态数据面**（AF_XDP / SPSC 流水线 / UMEM 环 / 用户态 socket 表），
传统内核工具观测的是内核协议栈，**看不到用户态数据面结构**。

| 内核工具盲区 | zlstack-cli 对应视图 |
|---|---|
| 看不到 AF_XDP 环水位 / UMEM 槽位 | `flow` / `nic`、`ring-depth` |
| 看不到 SPSC 无锁流水线与 Shard 分流 | `pipeline`、`workers` |
| 看不到用户态 socket 表 | `ss` |
| 看不到微秒级逐阶段时延 | `latency` |
| 无法把丢包归因到驱动/校验/溢出/路由 | `drop` |

详见 [01 项目总览](01-overview.md#2-为什么需要它架构背景)。

### Q2: 需要 zlstack daemon 才能用吗？

**是的**。zlstack-cli 通过管理 UDS 连接常驻运行的 `zlstackd` 拉取遥测快照。
唯一例外是 `dump-parse`（解析离线黑匣子文件，不交互 daemon）和 `completion`（纯客户端输出补全脚本）。

### Q3: 不指定 `-s` 时怎么找套接字？

默认只用 `abi.contract.paths.mgmt` 一个路径（`src/main.zig:DEFAULT_SOCK_PATH`），
不再探测 `/var/run/zlstack_mgmt.sock`、`/tmp/zlstack.sock` 等候选。

探测时不仅验证连接成功，还通过 `show info` 检查是否包含 `MgmtSchema`/`Kernel`/`Pid` 等管理面字段，
避免连上业务 socket 后拿业务数据当遥测。

显式 `-s` 指定时**严格使用该路径**，不可达即报错，绝不回退（避免连到错误实例）。

---

## 退出码类

### Q4: rc=2 到底是什么意思？是 daemon 挂了吗？

rc=2 有**两类**完全不同的原因，处置方向相反：

| `-j` 的 `data.reason` | 含义 | 处置 |
|---|---|---|
| `io_error` | 连接/IO 失败，`errno` 非 0 | 看 errno 表（[10 §2](10-troubleshooting.md)） |
| `daemon_runtime_not_initialized` | 进程活着、第一个 App 尚未注册 | **等应用拉起后重试，不要重启 daemon** |
| `unknown_command` | daemon 不认这条命令 | 升级 daemon（版本落后） |
| `empty_response` | 可达但该命令回空 | 不当实例已死处理 |

关键：**不能只看 errno**。daemon 可达但问不到某命令时 errno=0，
此时必须以 `reason` 字段为准。详见 [06 输出与 JSON 契约](06-output-json-contract.md#3-数据源不可达的信封形态)。

### Q5: rc=3 是什么意思？输出还能信吗？

rc=3 表示**部分视图降级**——至少一个查询失败但并非全挂。
失败的数据源会显式标注（`n/a`、`[✗]`、`[?]`），**绝不渲染成健康零值**。

只要看输出里的三个「不信任标记」就知道哪些不可信：
1. `[✗ DATA SOURCE UNAVAILABLE]` → 该节全不可信
2. `[!] 数据源不可达: …——本节对应读数 0 是占位值` → 精确到小节
3. `[?] 无法判定` / `unknown (容量未下发)` → 判定被主动放弃

详见 [10 §3](10-troubleshooting.md#3-输出全是-0--healthy还能信吗)。

### Q6: rc=4 是什么意思？我拼错了选项为什么是 4 不是 1？

所有用法错误统一 rc=4，不返回 1：
- 未知参数 / 缺值 / 非法取值
- 选项组合违规（如 `--count` 未配 `--watch`、`--watch-diff` 未配 `--watch -j`）
- 选项作用域违规（如 `--limit` 用于非 `ss`）
- `--output` 目标是非空文件且未加 `--force`
- 裸调用（无子命令）

脚本可以统一用 `rc != 0` 检测异常，用 `rc == 4` 区分"用法错"与"运行期问题"。

---

## 数据可信类

### Q7: 输出全是 0 / HEALTHY，还能信吗？

**不一定**。先看三个"不信任标记"是否出现：

1. `[✗ DATA SOURCE UNAVAILABLE]` 横幅 → 该节全不可信
2. `[!] 数据源不可达: …——本节对应读数 0 是占位值` → 精确到小节
3. `[?] 无法判定` / `unknown (容量未下发)` → 判定被主动放弃，不是"判定通过"

三者都没有、且检查项齐全时才是真健康。

反例：daemon 可达但 runtime 未就绪时，`drop` 不会显示"零丢包"，
而是 `[?] 诊断结论: 无法判定 —— show drop 数据源不可达（这不是零丢包）`。

详见 [10 §3](10-troubleshooting.md#3-输出全是-0--healthy还能信吗)。

### Q8: 为什么有些字段显示 `n/a` 而不是 0？

这是 **fail-closed** 设计的核心纪律：数据源不可达时显式标注 `n/a`，
**绝不把采集失败渲染成健康零值**。历史上把"没数据"伪装成"数据为 0 的健康实例"
是本仓最贵的静默失真，曾导致运维误判。

- 环容量未知时显示 `unknown (容量未下发)`，不算 ok 也不算饱和
- 旧 daemon 不下发 `lend_*` 遥测时，零拷贝命中率标注"不可计算"，不伪造 0%
- `stats.bin` 不认识布局时输出 SKIP，不渲染成全 0

### Q9: `latency` 没有分位数 / 全是 0 怎么办？

按 `-j` 的 `data.reason` 分支判断：

| reason | 含义 | 处置 |
|---|---|---|
| `source_unreachable` | `show prometheus` 问不到 | 解决连通性 |
| `daemon_runtime_not_initialized` | 导出里只有占位行 | 等 App 注册 |
| `latency_histogram_disabled` | trace SHM 未初始化 | 检查 daemon trace 配置 |
| `no_latency_metrics` | 没有带标签 latency 指标 | 升级 daemon |
| `no_latency_samples` | 没有任何调用量 | 确认业务流量 |

注意：`latency` 的分位数**唯一实时出处**是 `show prometheus` 的
`zlstack_latency_*{stage=".."}` 直方图导出，**不是** `show stage-json`。

详见 [10 §5](10-troubleshooting.md#5-latency-没有分位数--全是-0)。

---

## `--watch-diff` 类

### Q10: `--watch-diff` 怎么用？

```bash
zlstack-cli top --watch 5 -j --watch-diff
```

**三个必备条件**（缺一即 rc=4）：
1. `--watch <seconds>` —— 持续监控模式
2. `-j` / `--json` —— 增量按结构化字段对齐，文本表无法逐字段比对
3. `--watch-diff` —— 开启增量模式

首轮输出全量快照建基线，次轮起只列变化字段（含 Δ 与每秒速率、新增/消失字段）。
丢包类计数器增长会显式告警。

### Q11: `--watch-diff` 首轮输出全量，第二轮"本轮无任何数值变化"

这是设计如此：首轮建基线；无变化就是真无变化（会给出持平项数与不参与增量的非数值字段数）。

### Q12: `--watch-diff` 显示"基线保持上一轮不变"

本轮捕获为空/信封解析失败。**故意不喂空对象**，避免下一轮拿不存在的基线算增量。
可能原因：同时 `--output` 导致捕获通道被占用，或 daemon 不可达。

---

## `stats --verify-shm` 类

### Q13: `stats --verify-shm` 报 drift 怎么排查？

`status` 枚举即诊断路径：

| status | 含义 | 处置 |
|---|---|---|
| `pass` | 5 项计数器偏差均 ≤ 容差 | — |
| `drift` | 至少一项超差 | 低流量场景上调 `--drift-tolerance`；持续超差查 daemon 口径 |
| `inconclusive_sampling_moved` | 两次 UDS 快照不同 | 降低采样干扰 |
| `skipped_shm_missing` | 找不到 `stats.bin` | 确认 daemon 已写快照 |
| `skipped_format_unknown` | magic/version 不匹配 | 版本不匹配，升级 |
| `skipped_uds_fields_missing` | UDS 缺 rx/tx/rx_bytes/tx_bytes/errors | daemon 输出不完整 |

`-j` 输出的 `first_exceeding` 会直接点名哪个字段超差。详见 [10 §6](10-troubleshooting.md#6-stats---verify-shm-报-skip-或-drift)。

---

## 构建与开发类

### Q14: 构建报错找不到 `zlstack_abi`

`build.zig.zon` 通过相对路径依赖 `../zlstack-abi`，必须把它检出为兄弟目录：

```
z-link-net/
├── zlstack-abi/      ← 必须存在
└── zlstack-cli/
```

CI（`.github/workflows/ci.yml`）也做了双 checkout 来满足这个约束。

### Q15: `zig build test` 全绿但 `zig build` 报错

`zig build test` 不编译未被 test 引用的函数。视图格式串的 comptime 错误
（如 `{{` / `}}` 不配对）**只在 `zig build` 的可执行文件实例化中暴露**。

改代码时**两条都要跑**：

```bash
zig build          # 格式串 comptime 错误只在这里暴露
zig build test     # USAGE/覆盖/golden/冒烟
```

### Q16: 如何新增一个子命令/视图？

共 6 处必改 + 3 处验证。完整步骤见 [11 开发者指南](11-developer-guide.md#2-新增一个子命令视图标准流程)。

### Q17: 阈值可以在不改代码的情况下调整吗？

可以。环境变量 `ZLSTACK_CLI_THRESHOLDS` 支持 `key=value` 列表覆盖：

```bash
ZLSTACK_CLI_THRESHOLDS="ring_warn_pct=60,tx_invalid_warn=200" zlstack-cli top
```

分隔符：`,`、`;`、空格、制表符任意混用。未知键/非法数值静默忽略——
改完用输出里的 `生效阈值（ZLSTACK_CLI_THRESHOLDS 可覆盖）: ...` 一行核对实际值。

全表见 [12 §3](12-env-config.md#3-阈值覆盖zlstack_cli_thresholds)。

---

## 跨仓协议类

### Q18: zlstack-cli 和 zlstack daemon 之间的协议契约是什么？

三条契约链：

1. **管理 UDS 文本/JSON 遥测**：CLI 发 `show xxx\n`，daemon 回文本/JSON 后 `shutdown(SHUT_WR)` 半关闭，
   CLI 以 EOF 判定响应结束。
2. **stats.bin 文件布局**：CLI 侧保留带编译期 `@sizeOf` 断言的镜像定义
   （`src/shm_stats.zig`），由跨仓门禁对账。
3. **abi 类型**：`MgmtHeader`（16B）、`FlightLogEntry`（32B）、`metadata.version`——
   只在入口层（`main.zig`、`dump_parser.zig`）取用，视图层不直接依赖上游类型。

详见 [08 跨仓契约与协作](08-cross-repo-contract.md)。

### Q19: 旧 daemon 不支持某些命令怎么办？

CLI 对旧 daemon 的兼容基调是**显式降级而非静默**：

| 缺失能力 | CLI 表现 |
|---|---|
| 不支持 `*-json`（回纯文本） | 该节降级为文本解析或 n/a，不把文本塞进 JSON 信封 |
| 没有 `show prometheus` 延迟导出 | `latency` 走离线文件兜底，并给出成因码 |
| 没有 lend 遥测 | `tx`/`cc-stats` 标注"未下发"、零拷贝命中率"不可计算" |
| `show info` 无 Version/MgmtSchema | 实例身份字段为 null，`schema_match=false` |

详见 [10 §4](10-troubleshooting.md#4-旧-daemon--版本漂移兼容矩阵)。

---

## 高级类

### Q20: 可以同时连接多个 zlstackd 实例吗？

当前版本**不支持**多实例同时连接。每次运行只连接一个 daemon。
显式 `-s` 指定不同套接字分别运行即可。

多实例管理（跨实例聚合对比视图）在 Roadmap 中。详见 [01 §6](01-overview.md#6-roadmap项目方向)。

### Q21: `mirror` 命令为什么是占位？

`mirror` 的控制面已通（`mirror status/on/off`），但镜像数据面（TAP 注入 / PCAP 滚动转储）
仍待 daemon 落地。当前 `mirror status` 返回占位状态，`mirror on/off` 的三重 fail-closed 保护已就绪
（连接失败 rc=2；命令拼装超 256 字节拒绝 rc=4；改状态后未回显确认则 rc=3）。

### Q22: `--ascii` 模式下中文会乱码吗？

不会。`--ascii` 转码只发生在 `output.zig` 唯一出口，**状态与绘制符号**（`→ ↓ ✓ ✗ ⚠ ━ │ ├ └ ─ █ ░ Δ`）
分别写成 ASCII 替代符（`-> v OK X ! = | + ` - # - D`），**中文标签逐字节原样保留**。

渲染逻辑与列宽计算不受影响——转码在输出层而不是渲染层。

### Q23: 如何贡献代码？

遵循 Zig 0.16 风格与现有模块划分。提交前跑全套门禁：

```bash
zig fmt --check src build.zig
zig build check-version
zig build
zig build test --summary all
python3 scripts/check_render_alias.py src
./scripts/cli_e2e_mock.sh
```

详见 [11 开发者指南](11-developer-guide.md)。
