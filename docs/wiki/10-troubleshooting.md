# 10 故障排查手册

[← 返回 Wiki 首页](Home.md)

按「现象 → 判别 → 处置」组织。所有判别结论都能用 `-j` 的 `reason`/`status` 或退出码复核，
不必解析中文文案。

## 0. 第一步永远是 `doctor`

```bash
zlstack-cli doctor                 # UDS 可达性 / daemon 身份 / stats.bin / 延迟文件 / 颜色环境
zlstack-cli doctor -j | jq .       # 脚本化采集
```

doctor 输出 pass/warn/fail 三档：**FAIL 计入查询健康度**（导致 rc=3，全部失败时 rc=2），
WARN 只提示不改退出码（例如 `stats.bin` 缺失只影响 `stats --verify-shm` 能力）。
有 FAIL 时末尾会有一行明确的汇总，不靠退出码猜：

```text
  结果: 3 pass / 0 warn / 2 fail
  建议: 先确认 zlstackd 已启动（scripts/zlstack.sh list | run <name>），并用 -s 指定正确的 UDS 路径
错误: doctor 自检有 2 项 FAIL，CLI 以降级退出码结束（daemon 不可达时为 2，部分降级为 3）
```

## 1. 命令返回 rc=2（数据源不可用）

rc=2 有**两类**完全不同的原因，处置方向相反：

| 判别方式 | 现象 | 处置 |
|----------|------|------|
| `-j` 的 `data.reason == "io_error"` | 连接/IO 失败，`errno` 非 0 | 看 §2 errno 表 |
| `-j` 的 `data.reason == "daemon_runtime_not_initialized"` | 进程活着、第一个 App 未注册 | **等应用拉起后重试，不要重启 daemon** |
| `-j` 的 `data.reason == "unknown_command"` | daemon 不认这条命令 | 升级 daemon（版本落后） |
| `-j` 的 `data.reason == "empty_response"` | 可达但该命令回空 | 按"该命令当前没内容"处理，不当实例已死 |

人类可读输出里也能定位：stderr 汇总行形如
`错误: daemon 不可达（12 个查询全部失败），退出码 2——<errno 文案>（errno=N）`，
并且**每个受影响小节**都有 `[✗] 数据源不可达: …——本节对应读数 0 是占位值，不代表实测`。

## 2. errno 判别表（连接层）

| errno | 含义 | 最常见根因 | 处置 |
|-------|------|-----------|------|
| 2 ENOENT | 套接字文件不存在 | daemon 未启动；`-s` 与 daemon 配置路径不一致 | 启动 daemon 或修正 `-s` |
| 111 ECONNREFUSED | 文件在但无人监听 | **测试套件重跑留下的孤儿 socket 文件**；daemon 本体往往还活着 | 对比 `ss -xlnp` 中监听项 inode 与 `stat -c %i <path>`；用 `-s` 指向真实路径，**不要先重启** |
| 13 EACCES | 权限不足 | 非 root / 不在对应用户组 | `sudo` 或加组 |
| 110 ETIMEDOUT / 11 EAGAIN | 读回超时 | daemon 慢或卡死 | 先 `--timeout 15000` 复测；仍超时才判卡死 |

`doctor` 的 `daemon_reachable` 项与 `[✗ DATA SOURCE UNAVAILABLE]` 横幅都用同一套文案，
三处口径同源（`client.describeErrno` + `common.classifyUnreachable`）。

**注意**：errno 只是"最后一次 UDS 操作"的结果。daemon 可达但问不到某条命令时 errno 是 0，
此时输出会显示 `诊断: 无错误（errno=0）` 并紧跟一行 `成因: …`——以**成因行**为准。

## 3. 输出"全是 0 / HEALTHY"，还能信吗？

先看三个"不信任标记"是否出现：

1. `[✗ DATA SOURCE UNAVAILABLE]` 横幅 → 该节数值全部不可信（渲染为 n/a 或占位 0，并写明）；
2. `[!] 数据源不可达: …——本节对应读数 0 是占位值` → 同上，精确到小节；
3. `[?] 无法判定` / `unknown (容量未下发)` → 判定被主动放弃，不是"判定通过"。

三者都没有、且检查项齐全时才是真健康。反例（真实行为）：

```text
# daemon 可达但 runtime 未就绪
  [?] 诊断结论: 无法判定 —— show drop 数据源不可达（这不是零丢包）
```

另一个经典反例：旧 daemon 不下发 `lend_*` 遥测时，`tx` 不报"零拷贝 100%"，
而是 `Lend仲裁: [?] daemon 未下发 lend 遥测（借出池未启用或版本较旧）`，
并整体 rc=3。

## 4. 旧 daemon / 版本漂移兼容矩阵

| 缺失能力 | CLI 表现 | 判别 |
|----------|----------|------|
| 不支持 `show foo-json`（回纯文本） | 该节降级为文本解析或 n/a，不把文本塞进 JSON 信封 | `-j` 输出仍是合法信封；`data` 中该节缺失或为 `invalid_data_payload` |
| 没有 `show prometheus` 延迟直方图 | `latency` 走离线文件兜底，并给出成因码 | `-j` 的 `data.realtime_reason` |
| 没有 lend 遥测 | `tx`/`cc-stats` 标注"未下发"、零拷贝命中率"不可计算"，rc=3 | 输出出现 `[?] daemon 未下发` |
| `show info` 无 Version/MgmtSchema | 实例身份字段为 null，`schema_match=false`，并提示跨仓漂移 | `-j` 的 `instance`；e2e `MOCK_OLD_INFO=1` |
| runtime 未初始化 | 见 §1 | e2e `MOCK_NOT_READY=1` |

## 5. `latency` 没有分位数 / 全是 0

按 `-j` 的 `data.reason` 分支（详见 [06 §4](06-output-json-contract.md)）：

| reason | 含义 | 处置 |
|--------|------|------|
| `source_unreachable` | `show prometheus` 问不到 | 先解决连通性（§1/§2） |
| `daemon_runtime_not_initialized` | 导出里只有占位行 | 等 App 注册 |
| `latency_histogram_disabled` | daemon 侧 trace SHM 未初始化，直方图不聚合 | 检查 daemon trace 配置 |
| `no_latency_metrics` | 导出里没有带标签 latency 指标（daemon 早于该导出） | 升级 daemon |
| `no_latency_samples` | 没有任何调用量（可能确实没流量） | 先确认业务流量 |

走离线兜底时 `data.realtime_reason` / `realtime_reason_detail` 会同时交代实时来源
为何不可得——否则 `count=0` 会被误读为"全链路 0 延迟"。

## 6. `stats --verify-shm` 报 SKIP 或 drift

`status` 枚举即诊断路径（裁决顺序：先问有没有数据源，再问读不读得懂，最后才比数值）：

| status | 含义 | 处置 |
|--------|------|------|
| `pass` | 5 项计数器偏差均 ≤ 容差 | — |
| `drift` | 至少一项超差 | 低流量场景上调 `--drift-tolerance`；持续超差则查 daemon 口径（注意 CLI `-j` 里的 `first_exceeding` 会直接点名哪个字段） |
| `inconclusive_sampling_moved` | 两次 UDS 快照不同，结论不可采信 | 降低采样干扰或改用 `--watch` 观察 |
| `skipped_shm_missing` | 找不到 `stats.bin` | 确认 daemon 已写快照；`STATS_BIN` 可指定路径（doctor 用） |
| `skipped_format_unknown` | 文件在但 magic/version 不匹配 | daemon/CLI 版本不匹配，升级 |
| `skipped_uds_fields_missing` | UDS `show stats` 缺 rx/tx/rx_bytes/tx_bytes/errors 任一 | daemon 输出不完整，**不能**按 0 对账 |

容差默认 1.00%；`--drift-tolerance` 非法值（不可解析/负数）会告警并按默认值走，
不会静默按 0 处理（0 容差会把所有正常采样判成 drift）。

## 7. `--output` 被拒绝（rc=4）

```text
错误: 输出文件已存在且非空: /tmp/sample.txt
      默认拒绝截断（等价 shell noclobber）；确认覆盖请加 --force
```

这是**防误删**设计：判定作用于已打开 fd 的 statx，非空常规文件才拦；
`/dev/null`、FIFO 等特殊目标不受影响。需要覆盖时显式 `--force`。

## 8. `--watch` / `--watch-diff` 行为疑问

| 现象 | 解释 |
|------|------|
| 第 1 轮输出全量，第 2 轮"本轮无任何数值变化" | 设计如此：首轮建基线；无变化就是真无变化（会给出持平项数） |
| 显示"非数值字段 N 项不参与增量" | 字符串/null 字段不参与逐字段比对，只计数 |
| 显示"基线保持上一轮不变" | 本轮捕获为空/信封解析失败；**故意不喂空对象**，避免下一轮拿不存在的基线算增量 |
| 显示"跳过增量（数据通道被重定向？）" | 捕获通道被占用（例如同时 `--output`），本轮无法取 JSON |
| `--watch` 中断 | Ctrl+C/SIGTERM 优雅退出，**rc=0**（运维主动停止不算失败） |
| `--count` 未配 `--watch` | rc=4，`错误: --count 必须配合 --watch 使用` |

## 9. `ss` 过滤命中 0 行

```text
  [过滤] state=CLOSE_WAIT 命中 0 / 原始 2 行，本次显示 0 行
  [!] 过滤后无命中行（daemon 侧确实没有该状态的连接；不等于数据源失败）
```

**rc 仍为 0**：过滤没命中不是失败。若你怀疑是过滤条件写错，去掉 `--state/--sort/--limit`
看全量，或对照 `--sort` 白名单（未知键会当场 rc=4）。

## 10. 选项被拒（rc=4）速查

| 提示 | 原因 | 正确用法 |
|------|------|----------|
| `--limit/--state/--sort 仅适用于 ss 子命令` | 作用域错误 | 只在 `ss` 上使用 |
| `--sort 未知键 'x'，可选: recvq \| sendq \| port \| state` | 键拼写错误 | 用白名单键 |
| `--watch-diff 必须配合 --watch 使用` / `--watch-diff 需要 -j（增量按结构化字段对齐，文本表无法逐字段比对）` | 组合违规 | `--watch N -j --watch-diff` |
| `--count 必须配合 --watch 使用` | 组合违规 | `--watch N --count M` |
| `--drift-tolerance 缺少取值` | 空格写法未给值 | `--drift-tolerance 0.5` 或 `=0.5` |
| `stats 不接受参数 …` | stats 只认 `--verify-shm` / `--drift-tolerance` | 见 [04](04-subcommands.md) |
| 裸调用（无子命令） | 用法错误 | `-h` 看帮助 |

## 11. 排障工具箱

```bash
# 1) 三件套：连通/身份/文件
zlstack-cli doctor

# 2) 看 daemon 原话（绕过一切渲染与解析）
zlstack-cli -s <sock> --raw info
zlstack-cli -s <sock> --raw nic        # → show flow
zlstack-cli -s <sock> --raw latency    # → show prometheus

# 3) 看机读成因
zlstack-cli -s <sock> -j top | jq '.data.status?, .data.reason?, .data.errno?'

# 4) 观察计数器变化（证明数据面是否真的在动）
zlstack-cli -s <sock> --watch 1 -j --watch-diff flow

# 5) 交叉对账（UDS vs SHM）
zlstack-cli -s <sock> stats --verify-shm --drift-tolerance 1.0

# 6) 孤儿 socket 判定
ss -xlnp | grep zlstack ; stat -c '%i %n' /var/run/zlstack-mgmt.sock
```

## 相关页面

- 契约与成因码全表：[06 输出与 JSON 契约](06-output-json-contract.md)
- 真实输出样例：[09 输出样例集](09-output-samples.md)
- 测试场景矩阵（如何复现这些分支）：[07 测试与 CI 门禁](07-testing-ci.md)
