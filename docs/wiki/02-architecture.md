# 02 架构设计

[← 返回 Wiki 首页](Home.md)

## 1. 进程模型

zlstack-cli 是**单线程、一次性（one-shot）短生命周期进程**：

- 每次运行解析参数 → 探测/连接管理 UDS → 拉取若干遥测文本 → 渲染 → 按查询健康度定退出码退出。
- `--watch` 模式在同一进程内循环 dispatch，每轮重新解析套接字路径、重置健康度与查询缓存。
- 由 `--watch` 派生的信号处理（SIGINT/SIGTERM）只写一个 `std.atomic.Value(bool)` 全局标志，
  主循环在轮次边界检查；不设 `SA_RESTART`，让 `nanosleep` 被中断以快速响应退出。
- 内存分配统一用 `std.heap.c_allocator`（link libc），进程退出不追求完全回收。

## 2. 一次运行的主数据流

```
argv
 │  runMain（main.zig）
 ├─ 1. buildUsageText：帮助文本 = USAGE_HEAD + COMMANDS 生成清单 + USAGE_TAIL（分配失败退回静态头部）
 ├─ 2. thresholds.applyEnvOverrides()：ZLSTACK_CLI_THRESHOLDS 覆盖必须在任何视图判定前生效
 ├─ 3. 参数解析循环：全局选项（含取值）当场吞掉；stats 子参数 / ss 选项的作用域当场裁决
 ├─ 4. 选项组合校验：--count 必配 --watch；--watch-diff 必配 --watch 与 -j；
 │      --limit/--state/--sort 仅 ss；--sort 键白名单；非法即 rc=4
 ├─ 5. resolveSockPath：显式 -s 严格连接该路径（绝不回退）；未指定则按 DEFAULT_SOCK_CANDIDATES
 │      探测「能连上且确实是管理面」（show info 含 MgmtSchema/Kernel/Pid 任一）的候选，
 │      结果进程级缓存；本轮全失败时缓存失效、下轮重探
 ├─ 6. --output 打开（覆盖保护在已打开 fd 上 statx，消除 TOCTOU）→ configureColor（针对真实数据 fd）
 ├─ 7. client.setConnectTimeout / ASCII / pretty 等进程级配置
 └─ 8. dispatchCommand（每轮）
        ├─ resetQueryHealth + resetQueryCache + enableQueryCache（缓存只在单轮有效）
        ├─ setInstanceSock + probeInstanceIdentity（-j 输出溯源；文本模式也探测以发现跨仓 schema 漂移）
        ├─ --raw → executeRaw：按 COMMANDS.raw 直出 daemon 响应
        └─ switch (Handler) → views.renderXxx / executeStats / executeAll / dump_parser / completion
             │
             ├─ views/common.queryUds → client.Client（UDS 文本命令，EOF 定界）
             ├─ 解析 daemon 的 k=v / Key: value / JSON 文本（兼容两种格式）
             ├─ 渲染：format.zig（ANSI/单位/表格）→ output.zig（数据→fd1，诊断→fd2）
             └─ 健康度累加（QueryHealth.ok/failed/truncated/empty/not_ready/unknown_cmd）
 finally  finishWithQueryHealth：ok>0 且无失败 → 0；全部失败 → 2；部分降级 → 3
```

## 3. 模块分层

```
        ┌─────────────────────────────────────────────┐
入口层  │ main.zig   参数解析 / COMMANDS 单一来源 / 分发 / watch / 退出码 │
        │   ├── 只在这里取 abi.mgmt_proto 跨仓类型（入口层纪律）        │
        └──────┬──────────────┬───────────────┬───────┘
               │              │               │
支撑层   client.zig      output.zig       format.zig        thresholds.zig
        （UDS 通信+     （输出唯一通道、  （ANSI/单位/       （健康判定阈值
          errno 归因）    捕获模式、       表格绘制）        唯一定义处）
                          ASCII 转码出口）
               │              │               │
视图层   ┌──────▼──────────────▼───────────────▼───────┐
        │ views.zig（re-export façade）                │
        │ views/common.zig（查询/健康度/JSON 信封/解析工具）│
        │ views/<子命令>.zig ×25 文件（视图渲染 + 共享/工具） │
        └───────────────────────────────────────────────┘
离线数据  shm_stats.zig（stats.bin 布局唯一副本）  dump_parser.zig（黑匣子）
        watch_diff.zig（--watch-diff 增量引擎，纯函数）
```

依赖方向严格自上而下：**视图层不直接依赖上游 abi 类型**（它们只解析 `show *` 的文本/JSON）；
跨仓协议结构只在入口层（`main.zig`、`dump_parser.zig`）取用。这样 daemon 输出格式漂移时，
视图层是纯文本解析问题，不会演变成类型层编译灾难。

## 4. 核心设计决策

### 4.1 COMMANDS 表：一切的单一来源

`main.zig` 的 `CommandSpec`/`COMMANDS` 表同时驱动：

| 消费方 | 取用字段 |
|--------|----------|
| USAGE 帮助文本子命令清单 | `name`/`alias`/`args_hint`/`summary` + `group` 分组标题 |
| shell 补全（bash/zsh/fish） | 同上（`summary` 即补全描述，唯一来源） |
| `--raw` 映射 | `raw` 字段（子命令 → daemon 命令） |
| 分发路由 | `handler: Handler`（enum） |
| 覆盖率测试 | 表与 enum 的双向覆盖（enum 有死分支由表覆盖测试判红） |

`dispatchCommand` 的 `switch (handler)` 对 enum 穷举——新增分支忘接视图是**编译错误**。
历史上手抄清单曾出现「zsh 补全 27 项 / 表 24 条」这类靠人工对齐才没漂移的双份来源，
该设计就是为消灭它。

### 4.2 fail-closed：把「没数据」和「数据为 0」严格区分

- daemon 回复先过 `common.classifyDaemonReply` 定性：`telemetry` / `runtime_not_ready`
  （`runtime not initialized` 横幅）/ `unknown_command`（`Unknown command` 横幅）。
  把横幅当遥测喂解析器的结果是「所有键取不到 → 全渲染 0 → rc=0」，即把「还没数据」
  伪装成「数据全为 0 的健康实例」——本仓最贵的静默失真。
- 各视图 HEALTHY 判定 gate 在数据源可用性上；`lend` 遥测缺失（旧 daemon）不得伪造数值。
- `stats`/`all` 在不可达时输出 `daemon_unreachable` 信封并以 rc=2 退出。
- `shm_stats` 解析不认识布局时返回 `unknown` → 调用方必须输出 SKIP，不得渲染成全 0。
- `thresholds` 环占用判定：容量未知即 `Level.unknown`（返回 null 百分比），
  不退化成 0 或 CLI 假设值。

### 4.3 输出通道契约（P0）

- **数据**（表格/JSON/Prometheus 文本）→ fd 1，可被 `--output` 重定向到文件；
- **诊断**（错误/告警/进度提示）→ fd 2，不得污染管道与重定向文件。
- `output.beginCapture/endCapture` 把数据通道临时切到内存缓冲区，支撑三个场景：
  `all -j` 单文档聚合、`--watch-diff` 逐轮取 JSON、`--pager` 先收全文再分页。
- ASCII 转码只发生在输出唯一出口（`--ascii`），渲染逻辑与列宽计算不受影响，
  中文标签逐字节原样保留。

### 4.4 裸 syscall 的 errno 解包纪律

`std.os.linux.*` 返回 `usize`，错误以 `2^64-|errno|` 编码，因此 **`rc < 0` / `rc > 0`
对错误值恒真的写法全是坑**。本仓把它收口为唯一入口：

- `client.syscallErrno(rc)`：先判错、后取 fd/字节数。旧实现曾把 EAGAIN 编码值当字节数
  累加 → 无符号回绕 → 切片越界 panic（rc=134）。
- `output.writeAllFd` 同理：`.SUCCESS` 时 rc 才是已写字节数，EPIPE/EBADF 不再被当成
  "已写入天量字节" 而静默丢数据。
- errno 与出错路径**成对记录**（`setLastErrnoAt`），收进 `client.Session`，
  建连入口 `resetSession()` 清空——否则 `--watch` 里第 N+1 轮成功仍可能被报成第 N 轮的错。

### 4.5 隐式协议契约

- UDS 响应定界：zlstackd 完成响应后 `shutdown(SHUT_WR)` 半关闭，CLI 以 read 返回 0（EOF）
  判定响应结束。
- 响应上限 `MAX_RESP_CAP = 4MiB`：超出即停读并置 `truncated`（视图必须显式标注数据不完整）。
- 超时双层：单命令空闲超时由 `SO_RCVTIMEO/SO_SNDTIMEO` 保证（毫秒精度、100ms~300s clamp）；
  `sendCommand` 另有总体预算（timeout×8，clamp 到 [10s, 300s]）防"无限渗数据"死循环。
- 连续超时短路：`common` 记录 `consecutive_timeouts`，daemon 已确认无响应时后续查询
  不再逐个付满超时（12 查询 × 2s = 24s 挂起对运维不可接受），阈值取 2。

## 5. 测试架构概览

三层互不替代（详见 [07 测试与 CI 门禁](07-testing-ci.md)）：

| 层 | 载体 | 只能在这里暴露的缺陷 |
|----|------|----------------------|
| 单测 + golden + 渲染冒烟 | `zig build test`（`src/tests/`，回放替身 `uds_server.zig`） | 格式串 comptime 错误、渲染契约逐行变化 |
| `zig build` | 可执行文件实例化 | 未被 test 引用的函数的 comptime 错误 |
| e2e | `scripts/cli_e2e_mock.sh` + `mock_daemon.py`（真实进程 + 真实 UDS） | 退出码契约、JSON 信封、旧 daemon 降级、选项作用域 |

## 6. 新增视图/子命令的标准动作

1. `Handler` enum 加分支；`COMMANDS` 加 `CommandSpec`（name/alias/raw/handler/group/summary）。
2. `views/<新视图>.zig` 实现 `renderXxx(allocator, sock, is_json)`，只依赖 `views/common.zig`
   的查询与信封工具；在 `views.zig` re-export 并把模块加入 test 聚合块。
3. `dispatchCommand` 的 switch 补 arm（漏了是编译错误）；`raw` 必须指向 `DAEMON_COMMANDS`
   白名单里真实存在的命令（覆盖率单测会红）。
4. 判定阈值进 `thresholds.zig`，不许在视图里写裸魔术数。
5. 同步三处说明面：USAGE（自动）、补全（自动）、README 子命令表（手工，e2e 门禁查同源）。
6. `zig build test` + `zig build` + `./scripts/cli_e2e_mock.sh` 全绿。

## 7. 相关页面

- 模块逐文件剖析：[03 核心模块详解](03-core-modules.md)
- 视图与数据源矩阵：[05 视图层](05-views-layer.md)
- JSON 信封与退出码：[06 输出与 JSON 契约](06-output-json-contract.md)
- 新增视图/选项的逐步改动面：[11 开发者指南](11-developer-guide.md)
