# 12 环境变量与配置

[← 返回 Wiki 首页](Home.md)

zlstack-cli **没有配置文件**（刻意如此：一次性进程、无状态、无守护），所有可调项来自
命令行选项 + 少量环境变量。本页是它们的全表。

## 1. CLI 消费的环境变量

| 变量 | 作用 | 影响范围 | 空值语义 |
|------|------|----------|----------|
| `ZLSTACK_CLI_THRESHOLDS` | 阈值覆盖，`key=value` 列表（见 §3） | 所有含健康判定的视图 | 空串 = 不覆盖 |
| `ZLSTACK_LATENCY_FILE` | `latency` 离线兜底文件路径 | `latency` | 空串 = 用默认路径 |
| `ZLSTACK_BPF_PIN_DIR` | BPF pinned map 目录 | `bpf-state` | 空串 = `/sys/fs/bpf/zlstack` |
| `STATS_BIN` | `stats.bin` 路径（doctor 体检用） | `doctor` | 空串 = `/var/run/zlstack/stats.bin` |
| `NO_COLOR` | 存在且非空 → 关色（auto 模式下优先判定） | 全部渲染 | 空串 = 未设置 |
| `CLICOLOR_FORCE` | 非空且 ≠ `"0"` → 强制开色 | 全部渲染 | `"0"` = 不强制 |
| `TERM` | `dumb` → 关色 | 全部渲染 | — |
| `PAGER` | 分页器命令，可带多参数（如 `less -R -F -X`） | `--pager` | 空 = `less`（自动追加 `-R`） |

对应的命令行覆盖优先级更高：`--no-color` / `--color never` 直接压过关色环境变量，
`--latency-file` 压过 `ZLSTACK_LATENCY_FILE`。

## 2. 颜色决策顺序（`--color auto`，默认）

```text
NO_COLOR 存在        → 关
CLICOLOR_FORCE≠"0"  → 开
TERM=dumb            → 关
其他                 → 看「数据输出 fd」是否 TTY
```

注意探测对象是**数据输出 fd**（`--output` 时是那个文件，否则 fd1），不是固定 stdout——
避免"探测 stdout 却写 stderr"的错配。`--output` 到文件/管道时 auto 会自动关色。

实渲染样例（doctor 会把结论打出来）：

```text
  [✓] color_env          NO_COLOR=unset TERM=dumb=no
```

## 3. 阈值覆盖：`ZLSTACK_CLI_THRESHOLDS`

### 语法

```bash
ZLSTACK_CLI_THRESHOLDS="ring_warn_pct=60,tx_invalid_warn=200" zlstack-cli top
ZLSTACK_CLI_THRESHOLDS="lane_warn_pct=70;spsc_delivery_warn=1024" zlstack-cli ring-depth
```

- 分隔符：`,`、`;`、空格、制表符任意混用；
- 每项 `key=value`，无 `=` 的项直接跳过；
- **未知键、非法数值一律静默忽略**（不 panic、不改其他键），但生效条数可断言；
- 启动时应用一次（`main` 入口），进程内全局生效——所有视图阈值同源联动。

⚠️ 忽略是静默的：拼错键名不会报错，只会"看起来没生效"。改完用输出里的
`生效阈值（ZLSTACK_CLI_THRESHOLDS 可覆盖）: ...` 一行核对实际值。

### 可覆盖字段全表（`src/thresholds.zig`）

| 键 | 类型 | 默认 | 语义 |
|----|------|------|------|
| `ring_warn_pct` | f64 | 50.0 | 环占用到达该百分比 = 开始积压（提示档） |
| `ring_saturation_pct` | f64 | 85.0 | 环占用到达该百分比 = 接近饱和（计入不健康） |
| `tx_backlog_warn_pct` | f64 | 25.0 | `tx_submit - cq_completion` 占 TX 容量比例超此值 → completion 回收瓶颈 |
| `spsc_depth_warn` | u64 | 512 | SPSC 深度兜底阈值（仅在 daemon 未下发 lane 容量时使用） |
| `spsc_delivery_elevated` | u64 | 64 | 投递队列峰值深度提示档 |
| `spsc_delivery_warn` | u64 | 256 | 投递队列峰值深度告警档（计入背压） |
| `lane_warn_pct` | f64 | 50.0 | SPSC lane 占用着色阈值（下发 max 时按百分比） |
| `lane_saturation_pct` | f64 | 80.0 | SPSC lane 饱和阈值 |
| `tx_invalid_warn` | u64 | 100 | TX 无效描述符累计上限 |
| `conn_live_elevated` | u64 | 10000 | 活跃连接提示档 |
| `conn_live_warn` | u64 | 50000 | 活跃连接容量风险档 |
| `conn_pending_warn` | u64 | 100 | 待关闭/待 accept 积压上限 |
| `lend_flapping_switches` | u64 | 1000 | UMEM lend 水位切换次数上限（提示迟滞带过窄，不判 unhealthy） |

### 三条不可越界的规则

1. **容量未知 → `unknown`**：`ringLevel` 在 daemon 未下发容量时返回 `.unknown`，
   渲染为 `unknown (容量未下发)`，既不算 ok 也不算饱和；
2. 绝对值阈值只做兜底，能拿到容量时一律换算百分比（1024 槽在 2048 环里是 50%，
   在 65536 环里是 1.6%，同一数字两种含义）；
3. 阈值不许回到视图里做裸魔术数——新增阈值必须加字段 + 出处注释 + 边界单测。

## 4. 文件与路径约定

| 用途 | 默认路径 | 覆盖方式 |
|------|----------|----------|
| 管理 UDS（默认单一路径） | `abi.contract.paths.mgmt` | `-s/--sock`（显式指定，命中失败即报错、绝不回退） |
| SHM 统计快照 | `/var/run/zlstack/stats.bin` → `/dev/shm/zlstack_stats` | 无（doctor 的 `STATS_BIN` 只影响体检路径） |
| 延迟离线兜底 | `/tmp/zlstack_latency.json` | `--latency-file` / `ZLSTACK_LATENCY_FILE` |
| app-runtime 文本 | `/var/run/zlstack/app-runtime`（UDS `show app-runtime` 优先） | 无 |
| BPF pinned map | `/sys/fs/bpf/zlstack` | `ZLSTACK_BPF_PIN_DIR` |

`-s` 传的是"文件路径"而非目录；未显式指定时只用 `abi.contract.paths.mgmt`
（`src/main.zig:DEFAULT_SOCK_PATH`），且要求对端像管理面
（按 `MgmtSchema`/`Kernel`/`Pid` 等判据），避免连上业务 socket 后拿业务数据当遥测。

## 5. 构建与开发环境

| 项 | 值 |
|----|-----|
| Zig 版本 | `0.16.0`（`build.zig.zon.minimum_zig_version`，CI 的 `ZIG_VERSION`） |
| 依赖 | `zlstack_abi`，**相对路径** `../zlstack-abi`（必须兄弟目录） |
| 链接 | `link_libc = true`、`use_llvm = true` |
| 产物 | `zig-out/bin/zlstack-cli` |
| 版本单一真源 | `src/version.zig::VERSION`，必须与 `build.zig.zon` 的 `version` 一致 |

```bash
zig build                                  # 构建
zig build run -- -h                        # 直接跑
zig build test --summary all               # 单测（含 check-version 依赖）
zig build -Doptimize=ReleaseFast           # 性能对照
```

`zig build test` 会连带执行 `check-version`（grep `build.zig.zon` 中的 `.version = "<VERSION>"`），
所以版本不一致时连测试都进不去。

## 6. 测试脚本环境变量

### `scripts/cli_e2e_mock.sh`

| 变量 | 作用 |
|------|------|
| `CLI` | 被测二进制（默认 `zig-out/bin/zlstack-cli`） |
| `W` / `SOCK` | 工作目录与套接字前缀（脚本内部管理） |

### `scripts/mock_daemon.py`（场景开关，键集与真实 daemon 同源）

| 变量 | 场景 |
|------|------|
| `MOCK_STEP=<n>` | 每次查询让计数器递增，驱动 `--watch-diff` 增量 |
| `MOCK_NO_LEND=1` | 不下发 `lend_*`（旧 daemon）→ 零拷贝命中率"不可计算" + 部分降级 |
| `MOCK_OLD_INFO=1` | `show info` 无 Version/MgmtSchema → 跨仓漂移提示、`schema_match=false` |
| `MOCK_NOT_READY=1` | runtime 未初始化：`show` 回"waiting for first App registration" |
| `MOCK_FAIL_CMDS="show_queue,show_batch"` | 指定命令回错误/空 → 部分降级 rc=3 |
| `EXPECT_TEXT_JSON=<cmd>` / `EXPECT_TEXT_REPLY=<...>` | 模拟旧 daemon 回纯文本（不下发 `-json`） |
| `EXPECT_NO_PROM=1` | `show prometheus` 不可用 → latency 成因码分支 |

### 静态门禁脚本

| 脚本 | 检查 |
|------|------|
| `scripts/check_render_alias.py src` | 同一条 print 里复用格式化缓冲区 |
| `zlstack/scripts/gate/check_cli_daemon_key_contract.py` | CLI 解析键 vs daemon 输出键（strict/loose） |

## 7. 容器/CI 环境注意事项

- CI 里 `NO_COLOR` 常被平台预设；除非显式 `--color always`，快照对比应基于 `--no-color` 输出；
- `TERM` 在 CI 中常为 `dumb` → 自动关色；
- `--pager` 在管道环境会退化（分页器无法启动时**直出全量**，不报错、不静默截断）；
- `--watch` 需要真实 TTY 交互时才有的 Ctrl+C 行为，在 CI 里用 `--count` 限量退出。

## 相关页面

- 阈值与健康判定在视图中的用法：[05 视图层](05-views-layer.md)
- `stats --verify-shm` 的容差与 status：[04 子命令参考](04-subcommands.md)、[10 故障排查](10-troubleshooting.md)
- 构建/门禁清单：[11 开发者指南](11-developer-guide.md)
