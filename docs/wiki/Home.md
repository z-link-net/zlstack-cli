# zlstack-cli Repo Wiki

> 状态：CURRENT（2026-12-11 源码核查）。`src/` 47 个 `.zig`、14,784 行；顶层测试 177 项命名 + 2 项匿名（静态声明数）；本 Wiki 17 页（含本页、`_Sidebar`、`_Footer`）。

> zlstack 用户态网络栈的命令行运维与诊断工具 —— 仓库知识库（基准版本 v0.2.0）。

> 目录级入口见 [docs/INDEX.md](../INDEX.md)；本页是 Wiki 首页。

**zlstack-cli** 通过管理 UDS（Unix Domain Socket）连接常驻运行的 `zlstackd`，以结构化文本与
JSON 两种形式读取数据面性能数据（吞吐、时延分位数、丢包归因、容量、套接字表），
补充 `ip` / `ss` / `ethtool` 等内核视角工具看不到的用户态数据面结构。本 Wiki 面向三类读者：
使用者（运维/监控接入）、二次开发者（新增视图/选项）、契约维护者（跨仓协议对齐）。

当前命令面（静态声明数）：`COMMANDS` 25 条（含 `sysctl` 与 `completion`），
`DAEMON_COMMANDS` 44 条。

## 页面导航

| 页面 | 内容 | 适合谁 |
|------|------|--------|
| [00 快速入门](00-quick-start.md) | 5 分钟从零到可用：构建、首次运行、常用命令、接入监控 | 所有人，上手第一篇 |
| [01 项目总览](01-overview.md) | 定位、在 zlstack 体系中的架构位置、版本与依赖、Roadmap | 所有人，入门第二篇 |
| [02 架构设计](02-architecture.md) | 进程模型、数据流、模块分层、CommandSpec 单一来源设计、fail-closed 原则 | 二次开发者 |
| [03 核心模块详解](03-core-modules.md) | `main.zig` / `client.zig` / `output.zig` / `format.zig` / `shm_stats.zig` / `thresholds.zig` / `dump_parser.zig` / `watch_diff.zig` 逐模块剖析 | 改代码前必读 |
| [04 子命令参考](04-subcommands.md) | 全部子命令、全局选项、分组与 `--raw` 映射、daemon 命令白名单 | 运维使用 |
| [05 视图层（views）](05-views-layer.md) | `views.zig` re-export 入口、`common.zig` 共享层、各分类视图的数据源与渲染契约 | 新增/修改视图 |
| [06 输出与 JSON 契约](06-output-json-contract.md) | `zlstack.cli/v1` JSON 信封 7 键、退出码 0/2/3/4、`reason` 机读词汇表、errno 归因 | 脚本/监控集成 |
| [07 测试与 CI 门禁](07-testing-ci.md) | `zig build test` 三层测试、golden 渲染、e2e mock daemon、静态门禁脚本 | 每次提交改动 |
| [08 跨仓契约与协作](08-cross-repo-contract.md) | 与 `zlstack-abi` / `zlstack` daemon 的键名、魔数、stats.bin 布局对账机制 | 协议/上游变更 |
| [09 输出样例集](09-output-samples.md) | 各视图真实渲染片段、JSON 信封实样、降级/未就绪/不可达/`--watch-diff` 输出 | 集成方、校对解析逻辑 |
| [10 故障排查手册](10-troubleshooting.md) | 按现象排查：rc=2 两类成因、errno 表、伪健康识别、`--verify-shm` SKIP 分支 | 值班运维 |
| [11 开发者指南](11-developer-guide.md) | 新增子命令/全局选项/视图的完整改动面、测试写法、门禁失败对照表 | 二次开发者 |
| [12 环境变量与配置](12-env-config.md) | 全部 env 变量（含 13 个阈值键）、颜色决策顺序、路径约定、mock 场景开关 | 部署/调参 |
| [13 常见问题 (FAQ)](13-faq.md) | 按高频提问组织：入门/退出码/数据可信/watch-diff/跨仓/高级类 23 条 | 所有人 |

## 按角色阅读

- **第一次接触**：[00 快速入门](00-quick-start.md) → [01 项目总览](01-overview.md) → [04 子命令参考](04-subcommands.md) → [09 输出样例集](09-output-samples.md)
- **值班排障**：[10 故障排查手册](10-troubleshooting.md) → [06 输出与 JSON 契约](06-output-json-contract.md)
- **接监控**：[06 JSON 契约](06-output-json-contract.md) → [09 样例](09-output-samples.md) → [12 环境变量](12-env-config.md)
- **改代码**：[02 架构设计](02-architecture.md) → [03 核心模块](03-core-modules.md) → [05 视图层](05-views-layer.md) → [11 开发者指南](11-developer-guide.md)
- **查 FAQ**：[13 常见问题](13-faq.md) → 按需跳转详细页

## 仓库速览

```
zlstack-cli/
├── src/
│   ├── main.zig          # 入口：参数解析、分发、watch 循环、退出码（1174 行）
│   ├── command_table.zig # COMMANDS / DAEMON_COMMANDS 单一来源（USAGE、补全、raw 映射共用）
│   ├── client.zig        # UDS 客户端：connect、sendCommand、errno 归因（424 行）
│   ├── output.zig        # 统一输出通道：stdout/stderr 分离、捕获模式、ASCII 转码唯一出口（443 行）
│   ├── format.zig        # ANSI 颜色、单位换算、表格与进度条绘制（386 行）
│   ├── thresholds.zig    # 视图健康判定阈值唯一定义处，支持 env 覆盖（214 行）
│   ├── shm_stats.zig     # stats.bin 字节布局在 CLI 侧的唯一定义处 + 编译期布局断言（288 行）
│   ├── dump_parser.zig   # 黑匣子 FlightLog 32B 定长条目离线解析器（1066 行）
│   ├── watch_diff.zig    # --watch-diff 增量引擎：JSON 扁平化 + 基线比对（552 行）
│   ├── completions.zig   # bash/zsh/fish 补全脚本模板
│   ├── version.zig       # 版本单源（与 build.zig.zon 由门禁强制同步）
│   ├── views.zig         # 视图 re-export 入口（façade）
│   ├── views/            # 各分类视图实现（25 个文件），共享层为 views/common.zig
│   └── tests/            # uds_server 替身、golden 比对、渲染冒烟、client UDS 契约
├── scripts/
│   ├── cli_e2e_mock.sh   # 真实进程 + 真实 UDS 的端到端行为契约验收
│   ├── mock_daemon.py    # 回放替身 daemon（键集取自 zlstack 真实 mgmt_server 输出）
│   └── check_render_alias.py  # 静态门禁：禁止同一条输出调用复用格式化缓冲区
├── .github/workflows/ci.yml   # fmt + check-version + build + test + 静态门禁 + e2e
├── docs/                      # 文档入口：INDEX.md（总索引）+ wiki/（本 Wiki）
├── build.zig / build.zig.zon  # Zig 0.16 构建；相对路径依赖 ../zlstack-abi
└── README.md                  # 面向用户的一页式说明（与 USAGE/补全同源校验）
```

## 快速上手指令

```bash
zig build                       # 构建 → zig-out/bin/zlstack-cli
zig build test                  # 单测 + golden + 渲染冒烟 + client↔UDS 替身契约
zig build check-version         # build.zig.zon 与 src/version.zig 版本一致性
zig fmt --check src build.zig   # 格式门禁
./scripts/cli_e2e_mock.sh       # 端到端行为契约（自动构建缺失的二进制）

# 真实环境使用
zlstack-cli top                 # 全景看板
zlstack-cli -s /var/run/zlstack-mgmt.sock all   # 一键全量巡检
zlstack-cli stats | curl --data-binary @- http://pushgateway:9091/metrics/job/zlstack
```

## 本 Wiki 的维护约定

- 内容以源码为唯一事实来源；与代码冲突时以代码为准并回头修订本 Wiki。
- 子命令/选项清单的**权威来源**是 `src/main.zig` 的 `COMMANDS` 表与 `USAGE_HEAD`
  （三者与 README 的同源性由 `scripts/cli_e2e_mock.sh` 门禁守护），文档页只做解释性转述。
- 涉及跨仓契约（魔数、stats.bin 布局、daemon 键名）的描述必须与
  `zlstack-abi` / `zlstack` 上游逐字对齐，不得在 CLI 侧臆造取值。
