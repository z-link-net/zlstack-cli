# 01 项目总览

[← 返回 Wiki 首页](Home.md)

> 状态：CURRENT（2026-12-31 源码核查）。规模：`src/` 47 个 `.zig`、14,805 行；
> 顶层测试 178 项命名 + 2 项匿名（静态声明数）；`COMMANDS` 25 条、`DAEMON_COMMANDS` 44 条；视图文件已统一 snake_case。

## 1. 这是什么

zlstack-cli 是 [zlstack](../../../zlstack) 用户态网络栈的命令行运维与诊断工具。
它不是通用网络工具，而是针对 zlstack 内部数据面语义的观测与巡检入口：

- **只读为主**：通过管理 UDS 拉取遥测快照，不触碰数据面 hot path（写命令为
  `log-level` 动态调日志级别、`mirror` 镜像开关与 `sysctl set` 运行时参数调整）。
- **诊断导向**：丢包视图输出归因诊断树，容量视图输出 8 级流水线瓶颈结论，
  `diag-*` 输出联合定位工作流。
- **fail-closed**：数据源不可达/未就绪时显式告警并以非零码退出，不把采集失败渲染成
  健康的零值。
- **可脚本化**：Prometheus OpenMetrics 导出、统一的 `zlstack.cli/v1` JSON 信封、
  稳定的退出码契约（0/2/3/4），错误以结构化 `reason` 枚举码给出。

## 2. 为什么需要它（架构背景）

zlstack 采用**用户态常驻服务架构**：`zlstackd` 统一拥有 AF_XDP queues / XSK / UMEM / rings，
数据面保持固定 CPU ownership 与 zero-copy，每个 App 通过 SHM + 专用 ABI 交互。
传统内核工具（`ip`/`ss`/`ethtool`/`netstat`）观测的是内核协议栈，**看不到用户态数据面结构**：

| 内核工具盲区 | zlstack-cli 对应视图 |
|--------------|----------------------|
| 看不到 AF_XDP 环水位、UMEM 槽位 | `flow`/`nic`、`ring-depth` |
| 看不到 SPSC 无锁流水线与 Shard 分流 | `pipeline`、`workers` |
| 看不到用户态 socket 表 | `ss` |
| 看不到微秒级逐阶段时延 | `latency` |
| 无法把丢包归因到驱动/校验/溢出/路由 | `drop` |

## 3. 在 zlstack 体系中的位置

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
└────────────────────────────────────────────────────────────┘
              │ 管理 UDS（遥测快照 / 控制指令）
┌─────────────▼───────────────────────────────────────────────┐
│  运维层  zlstack-cli（top/flow/latency/pipeline/tx/drop/…）  │
└─────────────────────────────────────────────────────────────┘
```

管理协议：`MgmtHeader` 16 字节定长对齐，文本命令与二进制快照类型并存
（定义在 `zlstack-abi/src/mgmt_proto.zig`）。魔数按协议分域：

| 魔数 | 值 | 用途 | CLI 是否消费 |
|------|-----|------|--------------|
| `ZLST` | 0x5A4C5354 | IPC UDS 报文头与 `stats.bin` 文件头 | ✅ `src/shm_stats.zig:MAGIC`（与 daemon `stats_reader.STATS_FILE_MAGIC` 同值，由 abi linkage 测试锁定） |
| `ZLSC` | 0x5A4C5343 | App 控制环 | ❌ |
| `ZLMG` | 0x5A4C4D47 | 管理/遥测协议报头 | ❌（两侧都不消费具体取值，CLI 不复写，避免上游重命名拖红门禁） |

## 4. 技术栈与依赖

| 项 | 说明 |
|----|------|
| 语言/工具链 | Zig 0.16.0-dev 或更高（`build.zig.zon.minimum_zig_version = "0.16.0"`），`use_llvm = true`，link libc |
| 唯一外部依赖 | `zlstack_abi`（`build.zig.zon` 中相对路径依赖 `../zlstack-abi`，CI 需检出为兄弟目录） |
| IO 风格 | 连接与输出全部走 `std.os.linux.*` 裸 syscall（不引入 std.fs/std.Io），见 [03 核心模块](03-core-modules.md) 的 errno 解包纪律 |
| 版本 | CLI 版本单一真源 `src/version.zig`（当前 `0.2.0`），与 `build.zig.zon` 由 `zig build check-version` 强制同步 |
| 当前 CLI 版本与 ABI 版本在 `-v` 输出中一并呈现 | `zlstack-cli v0.2.0 (ABI v{major}.{minor}.{patch})` |

## 5. 能力矩阵（当前状态摘要）

- ✅ 8 大分类视图（top / flow / latency / pipeline / tx / drop / capacity / ss）
  + 增强诊断视图（conn-stats / ring-depth / bpf-state / cc-stats / workers / io-plane）
- ✅ 场景化联合诊断工作流：`diag-latency`、`diag-drop`、`diag-capacity`
- ✅ `-j/--json` 全视图结构化输出；`all -j` 单文档聚合（`data.views` 下 12 个视图）+ `instance` 实例身份
- ✅ `--watch`/`--count`/`--watch-diff` 持续监控与逐字段增量
- ✅ `dump-parse` 黑匣子解析（32B 定长 FlightLogEntry 解码、过滤、时间窗、JSON 导出）
- ✅ `doctor` 环境自检、`completion`（bash/zsh/fish）、`--pager` 分页、统一退出码
- ✅ `sysctl list|get|set`：读取与动态调整 daemon 运行时参数（`runtime` 类可热改，
  `restart_required` 类需重启后生效）
- ✅ 视图层拆分：`src/views/` 按分类独立成文件，`views.zig` 仅作 re-export 入口
- ⚠️ `mirror`（镜像抓包控制）为占位实现，等待管理协议二进制消息落地

### 5.1 默认管理套接字

默认路径单一：`abi.contract.paths.mgmt`（`src/main.zig:DEFAULT_SOCK_PATH` 直接取合约值）。
不再探测 `/tmp/zlstack.sock` 等候选，也不做连字符/下划线双命名回退；默认路径连上后还要通过
`show info` 中的 `MgmtSchema`/`Kernel`/`Pid` 任一键确认「确为管理面」，否则判为不可达（rc=2）。
显式 `-s` 时严格使用给定路径，不做身份判定。

## 6. Roadmap（项目方向）

1. **管理协议二进制化**：切换到 `zlstack-abi` 已定义的二进制消息类型
   （`req_sockets` / `req_workers_top` / `req_conntrack` / `req_mirror_control` / `req_trigger_dump`），
   以定长结构快照替代文本解析，提升大规模连接下的拉取效率与字段完整性。
2. **镜像抓包与黑匣子落地**：打通 `mirror` 的 TAP 注入 / PCAP 滚动转储控制面，
   以及 16MB 崩溃飞行记录仪快照的离线解析还原。
3. **JSON 输出完备化**：保持 `zlstack.cli/v1` 单文档信封契约，新增视图/字段有覆盖测试守护。
4. **持续指标模式**：`--watch`/`--count`/`--watch-diff` 已落地，继续演进。
5. **多实例管理**：同时连接多个 `zlstackd` 实例，提供跨实例聚合对比视图。

## 7. 延伸阅读

- 用户一页式说明：[README.md](../../README.md)（与 USAGE/补全同源，CI 校验）
- 架构与模块细节：[02 架构设计](02-architecture.md)、[03 核心模块详解](03-core-modules.md)
- 实际输出长什么样：[09 输出样例集](09-output-samples.md)
- 上手排障与调参：[10 故障排查手册](10-troubleshooting.md)、[12 环境变量与配置](12-env-config.md)
- 跨仓契约纪律：[08 跨仓契约与协作](08-cross-repo-contract.md)
