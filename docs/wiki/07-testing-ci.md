# 07 测试与 CI 门禁

[← 返回 Wiki 首页](Home.md)

## 1. 三个验证入口（改代码只记这三条）

CI（`.github/workflows/ci.yml`）与本仓/zlstack 仓 `ci_gate.sh` 跑的是**同一份入口**：

| 入口 | 覆盖什么 | 何时跑 |
|------|----------|--------|
| `zig build test` | 单测 + 渲染 golden（`conn-stats`/`workers` 逐行锁定，`nic` 健康/单源降级/全源不可达三态锁定）+ 全视图文本/JSON 冒烟 + client↔UDS 替身契约 | 每次改动 |
| `zig build` | 可执行文件实例化——视图格式串的 comptime 错误**只在这里**暴露（`zig build test` 不编译未被 test 引用的函数） | 每次改动 |
| `./scripts/cli_e2e_mock.sh` | 真实进程 + 真实 UDS 的行为契约（见 §4） | 改行为契约时 |

## 2. CI 流水线（GitHub Actions）

`ubuntu-24.04`，Zig `0.16.0`（`mlugg/setup-zig@v2`），步骤固定六道：

```
1. checkout zlstack-cli + checkout zlstack-abi   ← build.zig.zon 相对路径依赖，必须兄弟目录
2. zig fmt --check src build.zig
3. zig build check-version        ← build.zig.zon .version == src/version.zig VERSION
4. zig build
5. zig build test --summary all
6. python3 scripts/check_render_alias.py src     ← 静态门禁（与 zlstack ci_gate stage 12 同口径）
7. ./scripts/cli_e2e_mock.sh                     ← e2e
```

## 3. `zig build test` 的四个测试面

### 3.1 模块内单测

各 `.zig` 文件自带的 `test` 块（client.zig 的 errno 解包/超时 clamp/Session 复位/
NAMETOOLONG/静默 daemon TimedOut；common.zig 的回复定性/信封契约；
thresholds 的容量未知不可判定；dump_parser 的参数解析与解码等）。
`views.zig` 末尾的 test 聚合块把全部视图子模块拉进编译，防"惰性编译漏网"。

### 3.2 测试基础设施（`src/tests/`）

| 文件 | 角色 |
|------|------|
| `uds_server.zig` (158) | **最小 daemon 回放替身**：按「命令前缀 → 固定响应」表服务 `max_conns` 个连接；全裸 syscall，客户端靠对端半关闭看到 EOF（与真 daemon 同一定界契约） |
| `golden.zig` (81) | 渲染契约逐行比对：对"看不见的空白"免疫（剔行尾空格/制表符与末尾空白行），行内逐字符锁定——分节、标签、顺序、数值任一变动即暴露。负向用例传 `quiet=false` 之外还有讲究（见 §5 纪律） |
| `render_smoke.zig` (353) | **全视图渲染冒烟**：每个视图的文本分支与 JSON 分支真跑一遍——锁定视图可渲染（含格式串 comptime 正确性）、文本不混 ANSI、JSON 必须可解析且信封 `view/data` 齐全。回放载荷的键名/列序取自 zlstack daemon 真实 `show *` 输出 |
| `client_uds_test.zig` (112) | client 层 UDS 契约：connect / connectAny 候选回落 / sendCommand 逐字节相等 / 失败必有 errno。用统一替身（取代曾重复手写第二个 daemon 替身的 mock_daemon_test.zig）；`retryConnectAny` 消除替身线程 bind 竞态导致的 CI flaky |

### 3.3 覆盖率守卫用例

- `command table: dispatch covers ...`：`Handler` enum 与 `COMMANDS` 表双向覆盖，
  enum 里存在但无人使用的死分支由表覆盖测试判红。
- COMMANDS 的 `raw` 映射必须指向 `DAEMON_COMMANDS` 白名单内真实存在的 daemon 命令。
- 跨仓 abi linkage：锁定 CLI 真正消费的 `stats.bin` 魔数（`ZLST`）与结构体 `@sizeOf`。
  **不在 CLI 侧复写上游没人消费的字面量**（否则上游重命名无引用常量会拖红 CLI 门禁）。

## 4. e2e：`cli_e2e_mock.sh` + `mock_daemon.py`

真实二进制 + 真实 UDS 的行为契约验收。覆盖清单：

- 退出码 0/2/3/4 全路径（不可达汇总行必须带 errno 成因）
- JSON 信封 7 键；旧 daemon 降级（`EXPECT_TEXT_JSON=1`：不认识 `*-json` 回纯文本，
  CLI 不得把文本原样拼进信封）
- **`EXPECT_TEXT_REPLY=1`**：daemon 回非 JSON 文本但不说 Unknown（响应被截断/代理改写/
  旧版当普通 show）——直通防护 `jsonSection` 唯一的可达路径
- **`MOCK_FAIL_CMDS="show_queue,show_batch"`**：单数据源失效必须点名对应字段"不可用"
  而非 0，整体 rc=3；n/a 不伪造
- **`MOCK_NOT_READY=1`**：daemon 可达但 runtime 未就绪——伪健康拦截、prometheus 占位行、
  `latency` 递成因码而不是给一表 0
- **`EXPECT_NO_PROM=1`**：daemon 不认 `show prometheus`（连接层 errno=0），
  成因取自回复分类，不得印出"无错误（errno=0）"
- **`MOCK_NO_LEND=1`**：旧 daemon 不下发 lend 遥测，fail-closed 不得伪造数值
- **`MOCK_OLD_INFO=1`**：`show info` 无 Version/MgmtSchema → 跨仓漂移告警而非静默一致
- **`MOCK_STEP=N`**：计数器每请求 +N，验证 `--watch-diff` 基线/增量与速率
- 逐视图 `*-json` 与 daemon 形态**同形**（tx/pipeline/capacity/drop/flow/batch/wakeup
  曾统一回 `{"mock":true}`，导致 diag-latency/diag-capacity 解析路径恒为 null，
  一串 n/a + INDETERMINATE 被固化成"正常输出"）
- 选项作用域裁决、ss 过滤计数、USAGE/补全/README 三者选项面同源（README 漏记一个选项就红）、
  `--output` 覆盖保护（`--force` 才截断）

**mock daemon 纪律**：键集与字段形态严格取自 zlstack 真实 `mgmt_server`/`mgmt_writer`
输出，**不得在这里伪造 daemon 从不输出的键或形态**（把 `-json` 写成表格形态，
容量/百分比分支就会从所有 mock 用例里消失）。

## 5. 写用例的三条纪律（踩过坑的）

1. **测试里不要往 stderr 写非失败信息**。`--listen=-` 模式下子进程的**任何** stderr 写入，
   都会让 `zig build test` 在绿色门禁（RC=0、全部 pass）上打出 `+- run test w` /
   `failed command:` 的失败样式。需要走不可达/告警分支时先
   `output.quarantineStderr()` + `defer output.restoreStderr()`；
   golden 负向用例给 `compare(got, want, quiet=false)`——`std.testing` 的断言会在
   返回 error **之前**就把 diff 写进 stderr，拦不住。
2. **新断言先让它红**。用未含改动的二进制复跑一次：本仓曾有一条对 `drop -j` 的直通断言
   永远绿（mock 回 `Unknown command`，在上层已被判成 null，被测分支根本不可达）；
   补了"回非 JSON 文本但不说 Unknown"的 mock 场景后才真红。
3. **不在 CLI 侧复写上游没人消费的字面量**。只锁本仓真正消费的契约
   （结构体 `@sizeOf`、stats.bin 文件头魔数）。

## 6. 静态门禁脚本

### `scripts/check_render_alias.py`

禁止同一条输出调用复用格式化缓冲区（曾把 1200 显示成 9400——Zig 不保证实参求值顺序，
`out.print` 在所有实参求值完成后才输出，后写入者覆写前切片引用的字节）。

- 判定口径：统计输出调用实参中 `&标识符`（含下标/字段后缀）出现次数，**同一槽位**出现两次即失败；
  `&na[0]` 与 `&na[5]` 是不同槽位（安全），`&na[0]` 与 `&na[0]` 复用（失败）。
- 覆盖面：`.print/.err/.writePrint/.writeErr/.writeOut/allocPrint/bufPrint`
  （后两者的返回值同样被外层 print 一次性求值）。
- `--self-test` 先验规则自身（扫描时默认前置执行，规则不可靠则直接红）。

### 其余

- `scripts/mock_daemon.py`（600 行）：回放替身 daemon，环境变量场景开关见 §4。
- `scripts/cli_e2e_mock.sh`（462 行）：断言主体，缺二进制自动 `zig build`。

## 7. 本地运行全套测试

```bash
cd zlstack-cli
zig fmt --check src build.zig && \
zig build check-version && \
zig build && \
zig build test --summary all && \
python3 scripts/check_render_alias.py src && \
./scripts/cli_e2e_mock.sh
```

跨仓契约门禁（在 zlstack 仓跑）见 [08 跨仓契约与协作](08-cross-repo-contract.md)。

## 相关页面

- mock 场景开关全表（`MOCK_*` / `EXPECT_*`）：[12 环境变量与配置](12-env-config.md)
- 这些场景在终端里长什么样：[09 输出样例集](09-output-samples.md)
- 写新用例/新视图的逐步指引 + 门禁变红的逐项解释：[11 开发者指南](11-developer-guide.md)
