# 00 快速入门

[← 返回 Wiki 首页](Home.md)

> 5 分钟从零到可用：构建、首次运行、常用命令、接入监控。

## 1. 环境准备

### 1.1 工具链

```bash
zig version          # 需要 0.16.0-dev 或更高（build.zig.zon minimum_zig_version = "0.16.0"）
```

### 1.2 目录结构（兄弟仓）

`build.zig.zon` 通过相对路径依赖 `../zlstack-abi`，CI 与本地都必须把 `zlstack-abi` 检出为兄弟目录：

```
z-link-net/
├── zlstack-abi/      ← 协议定义（管理协议报头/元数据/FlightLog）
└── zlstack-cli/       ← 本项目
```

## 2. 构建

```bash
cd zlstack-cli
zig build                    # 构建 → zig-out/bin/zlstack-cli
zig build test               # 单测 + golden + 渲染冒烟 + client↔UDS 契约
zig build check-version      # build.zig.zon 与 src/version.zig 版本一致性
```

## 3. 首次运行

### 3.1 环境自检

```bash
./zig-out/bin/zlstack-cli doctor
```

输出示例：

```text
[✓] uds_path           /var/run/zlstack-mgmt.sock：存在
[✓] daemon_reachable   show info 返回 242 字节
[✓] daemon_identity    kernel=6.14.0 pid=12345 zero_copy=true
[✓] stats_bin          /var/run/zlstack/stats.bin 版本头 v1
[✓] latency_file       /tmp/zlstack_latency.json 可读
[✓] color_env          NO_COLOR=unset TERM=dumb=no

结果: 6 pass / 0 warn / 0 fail
```

- **FAIL** → 看输出提示的处置建议（[10 故障排查手册](10-troubleshooting.md)）。
- **WARN** → 不影响退出码（如 `stats.bin` 缺失只影响 `stats --verify-shm` 能力）。

### 3.2 全景看板

```bash
./zig-out/bin/zlstack-cli top                    # 全景综合看板
./zig-out/bin/zlstack-cli top --watch 5           # 每 5 秒刷新
./zig-out/bin/zlstack-cli top --watch 5 --count 12  # 共 12 轮后退出
```

### 3.3 一键全量巡检

```bash
./zig-out/bin/zlstack-cli all                     # 自动遍历全部视图
./zig-out/bin/zlstack-cli all -j                  # 单文档 JSON 聚合（12 视图）
```

## 4. 常用命令速查

| 场景 | 命令 |
|------|------|
| 全景看板 | `zlstack-cli top` |
| 丢包归因 | `zlstack-cli drop` |
| 逐阶段延迟 P50/P99 | `zlstack-cli latency` |
| 网卡吞吐与环水线 | `zlstack-cli flow` |
| SPSC 流水线分流 | `zlstack-cli pipeline` |
| TX 零拷贝水位 | `zlstack-cli tx` |
| 容量瓶颈分析 | `zlstack-cli capacity` |
| 套接字表 | `zlstack-cli ss` |
| Worker 分流均衡 | `zlstack-cli workers` |
| IO 平面装配状态 | `zlstack-cli io-plane` |
| Prometheus 指标 | `zlstack-cli stats` |
| 连接生命周期 | `zlstack-cli conn-stats` |
| 环深度背压判定 | `zlstack-cli ring-depth` |
| BPF/XDP map 状态 | `zlstack-cli bpf-state` |
| 拥塞控制统计 | `zlstack-cli cc-stats` |
| 延迟突增联合诊断 | `zlstack-cli diag-latency` |
| 丢包归因联合诊断 | `zlstack-cli diag-drop` |
| 容量瓶颈联合诊断 | `zlstack-cli diag-capacity` |
| 黑匣子解析 | `zlstack-cli dump-parse <file>` |

## 5. 接入监控（Prometheus / Pushgateway）

```bash
# 导出 Prometheus 标准指标
zlstack-cli stats | curl --data-binary @- http://pushgateway:9091/metrics/job/zlstack

# JSON 结构化输出（可用于自定义采集）
zlstack-cli -j top | jq '.data'
zlstack-cli -j all | jq -r '.data.views | keys[]'

# 持续监控 + 增量变化（只列动了的字段）
zlstack-cli top --watch 5 -j --watch-diff
```

## 6. 指定非默认套接字

```bash
# 显式指定（不可达即报错，绝不回退）
zlstack-cli -s /var/run/zlstack-mgmt.sock top

# 旧 daemon 缺某些遥测：rc=3 且显式标注，不伪造数值
zlstack-cli -s /tmp/other.sock tx
```

## 7. 退出码速查

| 码 | 含义 |
|----|------|
| `0` | 成功（全部遥测查询成功） |
| `2` | 数据源不可用（daemon 不可达，或可达但全部查询被拒/未就绪） |
| `3` | 部分视图降级（输出已标注不可信） |
| `4` | 用法错误（未知参数、缺值、非法取值、选项组合违规） |

## 8. 下一步

- **了解架构**：[01 项目总览](01-overview.md) → [02 架构设计](02-architecture.md)
- **查命令细节**：[04 子命令参考](04-subcommands.md)
- **看真实输出**：[09 输出样例集](09-output-samples.md)
- **排障**：[10 故障排查手册](10-troubleshooting.md)
- **改代码**：[11 开发者指南](11-developer-guide.md)
- **FAQ**：[13 常见问题](13-faq.md)
