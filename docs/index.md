# zlstack-cli 文档索引 (docs/)

> 架构图：[archify/zlstack-cli-architecture.html](archify/zlstack-cli-architecture.html)

> **文档状态：CURRENT（基准版本 v0.2.0）**
> 本目录是 `zlstack-cli` 仓库的知识库入口。内容以源码为唯一事实来源；
> 与代码冲突时以代码为准，并回头修订文档。

---

## 一、Repo Wiki（推荐入口）

| 页面 | 内容 | 主要读者 |
|------|------|----------|
| [wiki/Home.md](wiki/Home.md) | Wiki 首页、页面导航、按角色阅读路径、仓库速览 | 所有人 |
| [wiki/00-quick-start.md](wiki/00-quick-start.md) | 5 分钟从零到可用：构建、首次运行、常用命令速查、接入监控 | 所有人，上手第一篇 |
| [wiki/01-overview.md](wiki/01-overview.md) | 项目定位、在 zlstack 体系中的位置、能力矩阵、Roadmap | 入门 |
| [wiki/02-architecture.md](wiki/02-architecture.md) | 进程模型、主数据流、模块分层、COMMANDS 单一来源、fail-closed | 二次开发 |
| [wiki/03-core-modules.md](wiki/03-core-modules.md) | 逐文件剖析：`main` / `client` / `output` / `format` / `thresholds` / `shm_stats` / `dump_parser` / `watch_diff` | 改代码前 |
| [wiki/04-subcommands.md](wiki/04-subcommands.md) | 全部子命令、全局选项、分组、`--raw` 映射、daemon 命令白名单 | 运维 |
| [wiki/05-views-layer.md](wiki/05-views-layer.md) | views façade、`common.zig` 共享机制、各视图数据源与渲染契约 | 改视图 |
| [wiki/06-output-json-contract.md](wiki/06-output-json-contract.md) | `zlstack.cli/v1` 信封 7 键、退出码 0/2/3/4、`reason` 词汇表、`--verify-shm` status | 监控集成 |
| [wiki/07-testing-ci.md](wiki/07-testing-ci.md) | 三层测试、golden、e2e mock daemon、静态门禁、CI 流水线 | 每次提交 |
| [wiki/08-cross-repo-contract.md](wiki/08-cross-repo-contract.md) | 与 `zlstack-abi` / `zlstack` daemon 的键名、魔数、stats.bin 布局对账 | 协议变更 |
| [wiki/09-output-samples.md](wiki/09-output-samples.md) | 真实渲染片段、JSON 信封实样、降级/未就绪/不可达/`--watch-diff` 输出 | 集成方 |
| [wiki/10-troubleshooting.md](wiki/10-troubleshooting.md) | 按现象排查：rc=2 两类成因、errno 表、伪健康识别、SKIP 分支 | 值班运维 |
| [wiki/11-developer-guide.md](wiki/11-developer-guide.md) | 新增子命令/选项/视图的完整改动面、测试写法、门禁对照表 | 二次开发 |
| [wiki/12-env-config.md](wiki/12-env-config.md) | 环境变量全表（含 13 个阈值键）、颜色决策、路径约定、mock 开关 | 部署调参 |
| [wiki/13-faq.md](wiki/13-faq.md) | 常见问题 FAQ：入门/退出码/数据可信/watch-diff/跨仓/高级类 23 条 | 所有人 |
| [wiki/_Sidebar.md](wiki/_Sidebar.md) | GitHub Wiki 侧边栏导航 | 所有人 |
| [wiki/_Footer.md](wiki/_Footer.md) | GitHub Wiki 页脚（维护约定与版本信息） | 所有人 |

---

## 二、仓库内其他权威文档

| 文档 | 说明 |
|------|------|
| [README.md](../README.md) | 用户一页式说明；全局选项面由 `scripts/cli_e2e_mock.sh` 与 `--help` 同源校验 |
| `src/main.zig` 的 `COMMANDS` / `USAGE_HEAD` | 子命令与选项的**权威来源** |
| `src/thresholds.zig` | 阈值与健康判定口径的**权威来源** |
| `scripts/cli_e2e_mock.sh` | 行为契约（退出码 / 信封 / 降级）的**可执行规范** |

---

## 三、跨项目上下文

| 主题 | 位置 |
|------|------|
| 全生态文档索引 | [../../docs/INDEX.md](../../docs/INDEX.md) |
| zlcore 双后端契约 | [../../docs/p0-zlcore-dual-backend-contract.md](../../docs/p0-zlcore-dual-backend-contract.md) |
| zlstack daemon 侧文档 | [../../zlstack/docs/](../../zlstack/docs/) |
| ABI 定义（管理协议/结构体） | [../../zlstack-abi/](../../zlstack-abi/) |

---

## 四、维护约定

1. 文档以源码常量与真实输出为准：数字（子命令数、超时区间、容量上限、阈值默认值）
   必须能追到代码行，不得转述二手记忆。
2. 涉及跨仓契约（魔数、`stats.bin` 布局、daemon 键名）的描述必须与 `zlstack-abi` /
   `zlstack` 上游逐字对齐。
3. 新增子命令/选项时，同步更新 `wiki/04`、`wiki/06`（如涉及契约）与本索引。
4. 引用真实输出时注明来源（mock daemon 回放 / 真机抓取）与终端宽度影响。
5. 新增 Wiki 页面时，同步更新 `wiki/Home.md` 的页面导航表与本索引。
