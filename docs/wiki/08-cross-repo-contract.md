# 08 跨仓契约与协作

[← 返回 Wiki 首页](Home.md)

zlstack-cli 处在三仓协作链上：`zlstack-abi`（协议定义）→ `zlstack`（daemon 写入方/权威实现）
→ `zlstack-cli`（读取方）。本页汇总所有跨仓契约、对齐机制与变更流程。

## 1. 依赖关系

```
zlstack-abi  ──(build.zig.zon 相对路径依赖 ../zlstack-abi)──▶  zlstack-cli
zlstack      ──(管理 UDS 文本/JSON 遥测 + stats.bin 文件)──▶  zlstack-cli
```

- `build.zig.zon`：`.dependencies.zlstack_abi.path = "../zlstack-abi"`——
  **CI 与工作区都必须把 zlstack-abi 检出为兄弟目录**（见 `.github/workflows/ci.yml` 双 checkout）。
- CLI 只从 `abi.mgmt_proto` 与 `abi.metadata` 取符号，且只在入口层
  （`main.zig`、`dump_parser.zig`）：`MgmtHeader`（16B 定长，comptime 断言尺寸与 4 字节对齐）、
  `FlightLogEntry`（32B 定长）+ `FlightEventType`、`metadata.version`（`-v` 里的 ABI 版本）。

## 2. 契约清单与守护方式

| 契约 | CLI 侧位置 | 上游权威出处 | 守护机制 |
|------|-----------|--------------|----------|
| `stats.bin` 文件头与快照前缀布局（16B header + 5×u64） | `src/shm_stats.zig`（CLI 侧唯一镜像副本） | zlstack `src/observability/stats_reader.zig`（`StatsFileHeader` + `StatsSnapshot`） | `shm_stats.zig` 的 comptime `@sizeOf` 断言 + `check_cli_daemon_key_contract.py` 逐字段对账 |
| `stats.bin` 魔数 `ZLST` (0x5A4C5354) | `shm_stats.MAGIC` | daemon `stats_reader.STATS_FILE_MAGIC` | `zig build test` 的 abi linkage 用例锁定 |
| 管理协议魔数分域：`ZLST`（IPC 报文头/文件头）、`ZLSC`（App 控制环）、`ZLMG`（管理/遥测报头） | CLI 仅消费 `ZLST` | `zlstack-abi/src/mgmt_proto.zig`（F7 命名空间） | **`MGMT_MAGIC` 具体取值两侧都不消费，CLI 不复写**（纪律：不复写上游没人消费的字面量） |
| `show *` 输出键名（KV/JSON 每个 CLI 解析的键） | `views/*.zig` 解析器 | zlstack `src/observability/mgmt_server.zig` / `mgmt_writer.zig` | `check_cli_daemon_key_contract.py` 跨仓门禁（§3） |
| daemon 命令面 | `main.zig DAEMON_COMMANDS` 白名单 | mgmt_server 解析分支 | 白名单 + raw 映射覆盖率单测；历史上 `show conn-stats`/`show cc-stats` 不存在而被误映射，此后立此白名单 |
| 运行时未就绪横幅 `runtime not initialized...` / `Unknown command` 前缀 | `views/common.zig` `NOT_READY_PREFIX` / `UNKNOWN_CMD_PREFIX`（逐字对齐） | mgmt_server `isRuntimeFreeSubcommand` 分支 | e2e `MOCK_NOT_READY=1` 场景 |
| latency 直方图指标名 `zlstack_latency_{count,avg_us,p50_us,p90_us,p99_us,p999_us,max_us}{stage=".."}` | `views/latency.zig` | daemon `mgmt_writer.writePrometheusText`；阶段集 = `trace.zig` 的 15 个 `Stage`；`count=0` 的阶段不导出 | e2e `EXPECT_NO_PROM=1` + latency 成因码用例 |
| 延迟离线兜底文件 `/tmp/zlstack_latency.json` | `--latency-file` | daemon `trace.zig:writeLatencyJson` | e2e 文件兜底用例 |
| FlightLog 32B 条目与事件类型 | `dump_parser.zig` `KNOWN_EVENTS` | `zlstack-abi` `FlightLogEntry`/`FlightEventType` | abi 仓 comptime 尺寸断言 |

## 3. 跨仓键名契约门禁（在 zlstack 仓运行）

```bash
cd ../zlstack
python3 scripts/gate/check_cli_daemon_key_contract.py \
    --cli-src ../zlstack-cli/src --daemon-src src \
    --allowlist scripts/cli_daemon_key_allowlist.txt
```

背景：CLI 曾长期解析 daemon **从不输出**的键（`lend_hit`/`lend_spill`/`show conn-stats`），
命中率恒 0 却报 HEALTHY——静默失真比崩溃更贵。该脚本把漂移变成 fail-closed 门禁：

- **strict**（默认）：CLI 解析的每个键必须出现在 daemon 源码的**字符串字面量**里
  （`k=v` / `"k":` / 纯标识符字面量），缺失即幽灵键、门禁红。
- **loose**（`--loose-ok`）：放宽到 daemon 任意标识符（含结构体字段名），
  用于给 strict 的已知误报兜底。
- `--self-test` 单独验取键器自身。

## 4. mock/替身数据的同源纪律

三层测试数据都必须向真 daemon 看齐，**伪造形态会让门禁整体失真**：

- `scripts/mock_daemon.py`：键集与字段形态取自 zlstack 真实 `mgmt_server`/`mgmt_writer` 输出。
- `src/tests/render_smoke.zig` 回放载荷：键名/列序同样取自真实 `show *` 输出。
- 真实反面案例（写进 latency.zig 头注释）：mock 曾伪造 `{"handler":{"p50":..}}` 的
  stage-json 形态，CLI 照此解析——对着真 daemon 是一张零行空表，而 mock 门禁全绿。

## 5. 上游变更时的协作流程

1. **abi 布局变更**（`MgmtHeader`/`FlightLogEntry`/`StatsSnapshot`）：
   上游改后，CLI 同步 `shm_stats.zig` 镜像与 comptime 断言；跑
   `check_cli_daemon_key_contract.py` 逐字段对账；`zig build test` abi linkage 用例兜底。
2. **daemon 新增/改名 `show` 命令或键**：更新 `DAEMON_COMMANDS` 白名单与视图解析；
   `mock_daemon.py` 同步真实形态；跨仓门禁双向绿（新键在 daemon 有出处、CLI 有消费）。
3. **daemon 横幅文案变更**：同步 `views/common.zig` 的前缀常量，e2e 加场景。
4. CLI 新增消费上游字面量前，先确认**该字面量在本仓真的被解析**——只锁真正消费的契约。

## 6. 版本与兼容策略

- CLI 版本单源 `src/version.zig`（`check-version` 门禁）；`-v` 同时打印 ABI 版本
  （来自 `abi.metadata.version`），便于定位三仓组合。
- 对旧 daemon 的兼容基调是**显式降级而非静默**：缺 `*-json` 回文本、缺 prometheus 导出、
  缺 lend 遥测、缺身份行等场景都有专属成因码（见 [06](06-output-json-contract.md)），
  行为由 e2e 的 MOCK_* / EXPECT_* 场景矩阵锁定。
- 规划中的管理协议二进制化（`req_sockets`/`req_workers_top`/`req_conntrack` 等定长快照）
  将把大量文本键名契约替换为 abi 结构契约，届时本表的守护重心会从"键名对账"迁移到
  "结构体布局对账"。

## 相关页面

- 协议背景与全链路：[docs/p0-zlcore-dual-backend-contract.md](../../../docs/p0-zlcore-dual-backend-contract.md)（zlstack 体系文档）
- 测试场景矩阵：[07 测试与 CI 门禁](07-testing-ci.md)
- 旧 daemon 降级的实际表现：[09 输出样例集](09-output-samples.md)、[10 故障排查手册](10-troubleshooting.md)
