# 11 开发者指南

[← 返回 Wiki 首页](Home.md)

面向要**改代码**的人：环境、新增子命令/选项/视图的完整改动面、测试写法与门禁对照。

## 1. 环境准备

```bash
# 目录结构必须是兄弟仓（build.zig.zon 相对路径依赖 ../zlstack-abi）
z-link-net/
├── zlstack-abi/
└── zlstack-cli/

zig version          # 需要 0.16.0（build.zig.zon minimum_zig_version）
zig build            # → zig-out/bin/zlstack-cli
zig build test       # 单测 + golden + 冒烟 + client↔UDS 契约
```

CI 与本地一致：`zlstack-abi` 检出为 `zlstack-cli` 的兄弟目录。

## 2. 新增一个子命令/视图（标准流程）

以新增 `foo` 视图为例，共 6 处必改 + 3 处验证：

### ① `src/main.zig`：Handler enum

```zig
pub const Handler = enum {
    ...,
    foo,            // 新增分支
};
```

### ② `src/main.zig`：COMMANDS 表

```zig
pub const COMMANDS = [_]CommandSpec{
    ...,
    .{
        .name = "foo",
        .alias = null,                 // 有别名才填（如 flow/nic、workers/sw、stats/metrics）
        .raw = "show foo",             // 必须存在于 DAEMON_COMMANDS 白名单
        .handler = .foo,
        .group = .deep,                // panorama / deep / workflow / utility
        .summary = "一句话说明（USAGE 与 zsh 补全共用，唯一来源）",
        .args_hint = "",               // 有位置参数才填，如 "<file>"
    },
};
```

### ③ `src/views/foo.zig`：实现渲染

```zig
//! views/foo.zig: <一句话职责>
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");
const thresholds = @import("../thresholds.zig"); // 需要健康判定时

const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

pub fn renderFoo(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    const resp = queryUds(allocator, sock_path, "show foo") orelse {
        // fail-closed：不可达必须显式表达，绝不渲染成健康零值
        if (is_json) printJsonUnreachable("foo", sock_path) else warnDaemonUnreachable("show foo", sock_path);
        return;
    };
    defer allocator.free(resp);

    if (is_json) {
        // 第二个参数是 **JSON 文本**（必须是对象/数组字面量，不能是裸文本）
        printJsonEnvelope("foo", resp);   // 直通 daemon JSON；自组装则先 allocPrint 出 JSON 串再传入
        return;
    }

    // 文本渲染：同一 print 里禁止两次传同一个 &buf（check_render_alias.py 会红）
    var b1: [32]u8 = undefined;
    out.print("  RX: {s}\n", .{format.formatBytes(&b1, 0)});
}
```

要点：
- 签名统一 `(allocator, sock_path, is_json, ...)`；只有 `ss` 额外接 `SsSelector`。
- 只用 `common` 的查询/信封/解析工具，**不 import `zlstack_abi`**（入口层纪律）。
- 阈值一律走 `thresholds.current` / `ringLevel` / `countLevel`，禁止裸魔术数。
- 键解析用 `parseKvIntOpt` 判存在性（`parseKvInt` 缺省 0 只适合"0 是合法值"的场景）。

### ④ `src/views.zig`：re-export + 测试聚合

```zig
pub const renderFoo = @import("views/foo.zig").renderFoo;

test {
    ...,
    _ = @import("views/foo.zig");   // 漏了这行：zig build test 不会实例化该模块
}
```

### ⑤ `src/main.zig`：dispatchCommand 的 switch

```zig
switch (handler) {
    ...,
    .foo => try views.renderFoo(allocator, resolved, is_json),
}
```

漏掉 arm 会直接**编译错误**（switch 对 enum 穷举）。

### ⑥ `README.md`：子命令表补一行 + 需要时在"项目方向/当前状态"提一句

README 是用户文档，e2e 会校验 `--help` 的全部长选项都在 README 出现。

### 验证三连

```bash
zig build          # 格式串 comptime 错误只在这里暴露
zig build test     # USAGE 结构断言 / dispatch 覆盖 / raw 白名单 / golden / 冒烟
./scripts/cli_e2e_mock.sh
```

## 3. 新增一个全局选项

改动面固定为 7 处（漏一处就会被 e2e 或 USAGE 断言抓住）：

| 位置 | 动作 |
|------|------|
| `RuntimeOpts` | 加字段（含默认值 + 注释说明语义） |
| `runMain` 参数解析循环 | 解析 + 缺值/非法值 → `EXIT_USAGE` |
| 选项组合裁决段 | 若仅对某子命令有效，**必须当场拒绝**其他子命令（不许静默忽略） |
| `USAGE_HEAD` | 加一行说明（这是 `--help` 的唯一来源） |
| `bash_completion_head` / `zsh_completion_head` / `fish_completion_head` | 三份补全同步 |
| `README.md` 全局选项表 | 加一行（e2e 逐个检查 `--help` 长选项是否出现在 README） |
| `scripts/cli_e2e_mock.sh` | 若引入新的作用域/组合规则，加一条 `expect_rc` 断言 |

## 4. 修改阈值或健康判定

- 所有阈值定义在 `src/thresholds.zig::Thresholds`；**不要在视图里新增裸数字**。
- 环/队列类判定必须按容量百分比：用 `ringLevel(occupancy, capacity)`，
  容量未知时它会返回 `.unknown`，调用方必须渲染"不可判定"，不许当 ok 或 0%。
- 计数类用 `countLevel(value, elevated, warn)`；elevated 只提示、warn 计入不健康。
- 新增字段后同步单测（capacity 未知、边界值、env 覆盖生效三条）。

## 5. 测试写法

### 5.1 golden 渲染锁定

```zig
const golden = @import("golden.zig");
// 正向：逐字符锁定（行尾空白与末尾空行不参与）
try golden.compare(got, want, true);
// 负向（本应失败）：quiet=false 会打印 diff，但必须配 quarantineStderr
out.quarantineStderr();
defer out.restoreStderr();
try std.testing.expectError(error.TestExpectedEqual, golden.compare(got, wrong, false));
```

注意 `compare` 返回的是 `error.TestExpectedEqual`（不是自定义错误名），负向用例别写错错误名。

### 5.2 渲染冒烟（新视图必须加）

```zig
// src/tests/render_smoke.zig
// 用 uds_server 替身回放真实键集，文本分支与 JSON 分支各跑一次
const REPLIES_FOO = [_]uds.Reply{
    .{ .cmd = "show foo", .resp = FOO_REPLY },
    .{ .cmd = "show info", .resp = INFO_REPLY },
};
// 签名：uds.serve(path, replies, max_conns)（`max_conns` 服务满即退出）
```

### 5.3 e2e 场景

- 需要新 daemon 形态时，先在 `scripts/mock_daemon.py` 加环境变量开关，
  **键集与形态必须与真实 daemon 一致**；
- 在 `scripts/cli_e2e_mock.sh` 用 `start_mock "<ENV=1>"` + `expect_rc` /
  `expect_grep` / `expect_ngrep` 断言；
- 断言路径要打真实键（如 `data.flow.ingress_packets`），不要打 fixture 自创的顶层表。

### 5.4 三条纪律

1. 测试别往 stderr 写非失败信息（会污染 `--listen=-` 日志，绿色门禁也像挂了）——
   用 `output.quarantineStderr()` / `restoreStderr()` 配对隔离。
2. **新断言先让它红**：用未含改动的二进制复跑，确认它真的能捕获目标缺陷。
3. 不在 CLI 侧复写上游没人消费的字面量（只锁 `@sizeOf` 与实际消费的魔数）。

## 6. 门禁与常见失败对照

| 门禁 | 典型失败信息 | 根因 |
|------|--------------|------|
| `zig fmt --check src build.zig` | `- ... + ...` 格式差异 | 未格式化 |
| `zig build check-version` | grep 非 0 | `build.zig.zon.version` ≠ `src/version.zig` |
| `zig build` | comptime 错误指向格式串 | 未被 test 引用的函数格式串错误（`{{`/`}}` 不配对） |
| `zig build test` | `command table: dispatch covers ...` | Handler enum 与 COMMANDS 不一致（死分支/漏登记） |
| 同上 | raw 映射白名单断言 | `raw` 指向 DAEMON_COMMANDS 之外（历史上 `show conn-stats` 就不存在） |
| 同上 | golden 逐行 diff | 渲染文本变化未同步 golden |
| `check_render_alias.py` | `[FAIL] 渲染调用存在缓冲区复用（数值会被后来者覆写）` | 同一 print 里两次传 `&buf` |
| `cli_e2e_mock.sh` §10 | `--help 里没有子命令 X` / `zsh 补全里没有子命令 X` | COMMANDS 加了但补全/USAGE 生成链路断了 |
| 同上 §12 | `README 未记录选项 --xxx` | 加了选项没写 README |
| 同上 | 退出码期望不符 | 降级/不可达路径的 rc 计算被改坏 |

## 7. 提交前检查清单

```bash
zig fmt --check src build.zig
zig build check-version
zig build
zig build test --summary all
python3 scripts/check_render_alias.py src
./scripts/cli_e2e_mock.sh
```

- [ ] 新增子命令：Handler / COMMANDS / views 模块 / views.zig / dispatch / README 六处齐改
- [ ] 新增选项：RuntimeOpts / 解析 / 作用域裁决 / USAGE_HEAD / 三份补全 / README 齐改
- [ ] 新视图有：文本分支、`-j` 分支、不可达分支、render_smoke 用例
- [ ] 阈值进 `thresholds.zig`，容量未知场景有断言
- [ ] 解析 daemon 新增键前，确认它确实是 daemon 输出（跨仓门禁 + mock 同源）
- [ ] golden 变化是**有意**的（对照 diff 逐行确认，不是"反正更新基线"）

## 相关页面

- 模块职责边界：[03 核心模块详解](03-core-modules.md)
- 视图层契约：[05 视图层](05-views-layer.md)
- 测试与 CI 细节：[07 测试与 CI 门禁](07-testing-ci.md)
- 跨仓契约变更流程：[08 跨仓契约与协作](08-cross-repo-contract.md)
