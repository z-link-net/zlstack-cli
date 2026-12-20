//! 用户态极速网络协议栈的命令行运维工具。
//!
//! 提供结构化、全维度、深层分类的数据面性能透视、微秒时延画像与零丢包诊断。

const std = @import("std");
pub const out = @import("output.zig");
pub const completions = @import("completions.zig");
const commands = @import("commands.zig");
const command_table = @import("command_table.zig");
pub const verify_shm_mod = @import("verify_shm.zig");
pub const abi = @import("zlstack_abi");
pub const mgmt = abi.mgmt_proto;
pub const format = @import("format.zig");
pub const views = @import("views.zig");
pub const client = @import("client.zig");
pub const thresholds = @import("thresholds.zig");
pub const shm_stats = @import("shm_stats.zig");
pub const dump_parser = @import("dump_parser.zig");
const watch_diff = @import("watch_diff.zig");

/// `--watch-diff` 每轮最多列出多少条变化（按 |Δ| 降序截断，超出部分给计数）。
/// 取 40：一屏能看完，且高幅变化始终排在前面。
const WATCH_DIFF_LIMIT: usize = 40;

pub const DEFAULT_SOCK_PATH = abi.contract.paths.mgmt;

/// CLI 版本号 — P3#25: 从 version.zig 模块读取，与 build.zig.zon 保持同步
const version_mod = @import("version.zig");
const swallowed = @import("swallowed.zig");
pub const CLI_VERSION = version_mod.VERSION;

/// USAGE 头部：标题、用法与全局选项。
/// 选项段手工维护（它与 COMMANDS 不重叠）；**子命令清单不在这里**——由
/// usageCommandsAlloc 从 COMMANDS 生成。手抄清单曾出现「zsh 补全 27 项 / 表 24 条」这类
/// 靠人工对齐才没漂移的双份来源，新增子命令时漏写帮助是迟早的事。
pub const USAGE_HEAD =
    \\zlstack-cli: 用户态极速协议栈诊断与性能透视工具
    \\
    \\用法:
    \\  zlstack-cli [全局选项] <子命令> [参数...]
    \\
    \\全局选项:
    \\  -s, --sock <path>       指定管理 UDS 套接字路径 (默认: contract.paths.mgmt)
    \\  -j, --json              以 JSON 结构化格式输出
    \\  --pretty                JSON 美化缩进输出 (配合 -j 使用)
    \\  --no-color              禁用 ANSI 颜色码 (等价 --color never)
    \\  --color <mode>          颜色策略: auto|always|never (默认 auto，遵循 NO_COLOR/TERM=dumb)
    \\  --ascii                 使用 ASCII 字符替代 Unicode 块字符 (非 UTF-8 终端)
    \\  --watch <seconds>       持续监控模式，每隔 N 秒刷新 (支持全部子命令)
    \\  --count <N>             配合 --watch，最多刷新 N 轮后退出
    \\  --watch-diff            配合 --watch 与 -j：只显示相对上一轮的字段增量（含速率）
    \\  --timeout <ms>          UDS 命令超时 (默认: 5000ms)
    \\  --output <file>         输出重定向到文件 (默认: stdout)
    \\  --force                 允许 --output 截断已存在的非空文件（默认拒绝，防误删旧采样）
    \\  --raw                   原始模式，直接输出 daemon 响应不经渲染
    \\  --pager                 文本输出经 $PAGER（默认 less -R）分页浏览；JSON/重定向时自动忽略
    \\  --no-pager              显式关闭分页（脚本/管道场景覆盖配置文件里的 pager）
    \\  --latency-file <path>   指定延迟采样文件路径 (默认: /tmp/zlstack_latency.json)
    \\  --limit <n>             [ss] 只保留排序后前 N 行（CLI 侧过滤，daemon 不下推条件）
    \\  --state <state>         [ss] 按套接字状态过滤（如 ESTAB / CLOSE_WAIT / LISTEN）
    \\  --sort <key>            [ss] 排序键: recvq | sendq | port | state
    \\  -h, --help              显示帮助信息
    \\  -v, --version           显示工具版本
;

/// USAGE 尾部：退出码契约（脚本可依赖）。
/// rc=2 的口径必须包含「daemon 可达但本次全部查询被拒/未就绪」——只写「不可达」
/// 会让调用方把「进程活着但没数据」误当成网络故障去重连。
const USAGE_TAIL =
    \\退出码: 0=成功 2=数据源不可用(daemon 不可达，或可达但全部查询被拒/未就绪) 3=部分视图降级 4=用法错误
;

/// 分配失败时的降级帮助文本：至少还能看到用法与退出码。
pub const USAGE_FALLBACK = USAGE_HEAD ++ "\n\n（子命令清单生成失败：内存分配不可用）\n" ++ USAGE_TAIL ++ "\n";

/// 完整帮助文本（进程级）：runMain 启动时由 COMMANDS 生成一次，之后只读。
var usage_text: []const u8 = USAGE_FALLBACK;
var g_json_mode: bool = false;

/// 打印帮助文本（四个调用点共用，避免有的分支还在打旧的手抄清单）。
fn printUsage() void {
    out.print("{s}", .{usage_text});
}

/// 全局运行时选项（解析自命令行参数）
const RuntimeOpts = struct {
    sock_path: []const u8 = DEFAULT_SOCK_PATH,
    sock_explicit: bool = false,
    is_json: bool = false,
    pretty_json: bool = false,
    no_color: bool = false,
    color_mode: format.ColorMode = .auto,
    ascii_bar: bool = false, // P3#23: ASCII 进度条模式
    watch_interval_sec: ?u32 = null,
    count: ?u32 = null, // 循环次数上限（配合 --watch）
    latency_file: ?[]const u8 = null,
    timeout_ms: u32 = 5000, // P3#14: UDS 命令超时
    output_file: ?[]const u8 = null, // P3#15: 输出重定向
    force_output: bool = false, // --output 覆盖保护旁路（需显式 --force）
    raw_mode: bool = false, // P3#18: 原始模式
    pager: bool = false, // 文本输出交给 $PAGER 分页
    watch_diff: bool = false, // --watch-diff：逐字段增量（必须配 --watch 与 -j）
    /// ss 的 CLI 侧过滤条件。daemon 不下推过滤，因此「取全量 → 本地筛」是唯一可行路径；
    /// 作用域由 runMain 裁决：其他子命令带这些选项直接用法错误，绝不静默忽略。
    ss_limit: ?usize = null,
    ss_state: ?[]const u8 = null,
    ss_sort: []const u8 = "",
};

/// 子命令处理分支标识。
/// 与 COMMANDS 表一一对应：dispatchCommand 的 switch 对 enum 穷举，新增分支忘接视图会是编译错误；
/// enum 里存在但无人使用的死分支由表覆盖测试判定（见 "command table: dispatch covers ..."）。
/// 生成 completion 使用的子命令列表（含别名，空格分隔）。
pub fn commandListAlloc(allocator: std.mem.Allocator) ![]u8 {
    var list = std.ArrayList(u8).empty;
    errdefer list.deinit(allocator);
    for (COMMANDS, 0..) |spec, idx| {
        if (idx != 0) try list.append(allocator, ' ');
        try list.appendSlice(allocator, spec.name);
        if (spec.alias) |a| {
            try list.append(allocator, ' ');
            try list.appendSlice(allocator, a);
        }
    }
    return list.toOwnedSlice(allocator);
}

/// USAGE 命令清单的名称列宽（格式串与该常量同源）。
pub const USAGE_NAME_COL: usize = 28;
const USAGE_LINE_FMT = "  {s:<" ++ std.fmt.comptimePrint("{d}", .{USAGE_NAME_COL}) ++ "}{s}\n";

/// 一个子命令在清单里的展示名：`name[, alias][ args_hint]`（别名与主名同行，不额外占行）。
pub fn usageLabel(spec: CommandSpec, buf: []u8) ![]const u8 {
    var pos: usize = 0;
    pos += (try std.fmt.bufPrint(buf[pos..], "{s}", .{spec.name})).len;
    if (spec.alias) |a| pos += (try std.fmt.bufPrint(buf[pos..], ", {s}", .{a})).len;
    if (spec.args_hint.len > 0) pos += (try std.fmt.bufPrint(buf[pos..], " {s}", .{spec.args_hint})).len;
    return buf[0..pos];
}

/// 生成 USAGE 的子命令清单段：每条 COMMANDS 恰好一行，按 GROUPS 分节。
pub fn usageCommandsAlloc(allocator: std.mem.Allocator) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    var label_buf: [128]u8 = undefined;

    for (GROUPS) |group| {
        var printed_title = false;
        for (COMMANDS) |spec| {
            if (spec.group != group.id) continue;
            if (!printed_title) {
                try buf.print(allocator, "{s}\n", .{group.title});
                printed_title = true;
            }
            const label = try usageLabel(spec, &label_buf);
            try buf.print(allocator, USAGE_LINE_FMT, .{ label, spec.summary });
        }
        if (printed_title) try buf.append(allocator, '\n');
    }
    return buf.toOwnedSlice(allocator);
}

/// 完整帮助文本：静态头部 + 生成的命令清单 + 静态退出码尾注。
pub fn buildUsageText(allocator: std.mem.Allocator) ![]u8 {
    const cmds = try usageCommandsAlloc(allocator);
    defer allocator.free(cmds);

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, USAGE_HEAD);
    try buf.appendSlice(allocator, "\n\n");
    try buf.appendSlice(allocator, cmds);
    try buf.appendSlice(allocator, USAGE_TAIL);
    try buf.appendSlice(allocator, "\n");
    return buf.toOwnedSlice(allocator);
}

/// 生成 zsh completion 的 subcommands 数组内容（别名各占一项，描述与 USAGE 同源）。
pub fn zshSubcommandsAlloc(allocator: std.mem.Allocator) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    for (COMMANDS) |spec| {
        try buf.print(allocator, "        '{s}:{s}'\n", .{ spec.name, spec.summary });
        if (spec.alias) |a| try buf.print(allocator, "        '{s}:{s}'\n", .{ a, spec.summary });
    }
    return buf.toOwnedSlice(allocator);
}

/// 完整 zsh 补全脚本：手写的只有选项段，子命令项由 COMMANDS 生成。
fn buildZshCompletion(allocator: std.mem.Allocator) ![]u8 {
    const items = try zshSubcommandsAlloc(allocator);
    defer allocator.free(items);

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, completions.zsh_completion_head);
    // 多行字面量末行不带换行：不补这一行，第一个子命令项会被挤到 `subcommands=(` 同一行
    try buf.append(allocator, '\n');
    try buf.appendSlice(allocator, items);
    try buf.appendSlice(allocator, completions.zsh_completion_tail);
    return buf.toOwnedSlice(allocator);
}

/// 生成 fish completion 的 subcommands 数组内容。
pub fn fishSubcommandsAlloc(allocator: std.mem.Allocator) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    for (COMMANDS) |spec| {
        try buf.print(allocator, "complete -c zlstack-cli -n \"__fish_use_subcommand\" -a \"{s}\" -d \"{s}\"\n", .{ spec.name, spec.summary });
        if (spec.alias) |a| try buf.print(allocator, "complete -c zlstack-cli -n \"__fish_use_subcommand\" -a \"{s}\" -d \"{s}\"\n", .{ a, spec.summary });
    }
    return buf.toOwnedSlice(allocator);
}

/// 完整 fish 补全脚本：选项段静态维护，子命令项由 COMMANDS 生成。
fn buildFishCompletion(allocator: std.mem.Allocator) ![]u8 {
    const items = try fishSubcommandsAlloc(allocator);
    defer allocator.free(items);

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, completions.fish_completion_head);
    try buf.appendSlice(allocator, items);
    return buf.toOwnedSlice(allocator);
}

/// 统一退出码契约（写入 README，脚本可依赖）。
const exit_codes = @import("exit_codes.zig");
pub const EXIT_OK = exit_codes.EXIT_OK;
pub const EXIT_USAGE = exit_codes.EXIT_USAGE;
pub const EXIT_DAEMON_UNREACHABLE = exit_codes.EXIT_DAEMON_UNREACHABLE;
pub const EXIT_DEGRADED = exit_codes.EXIT_DEGRADED;
pub const isValidLogLevel = commands.isValidLogLevel;
pub const parseDriftTolerance = commands.parseDriftTolerance;
pub const Handler = command_table.Handler;
pub const CommandGroup = command_table.CommandGroup;
pub const GroupSpec = command_table.GroupSpec;
pub const GROUPS = command_table.GROUPS;
pub const CommandSpec = command_table.CommandSpec;
pub const COMMANDS = command_table.COMMANDS;
pub const DAEMON_COMMANDS = command_table.DAEMON_COMMANDS;
pub const daemonCommandExists = command_table.daemonCommandExists;
pub const findCommand = command_table.findCommand;
pub const rawCommandFor = command_table.rawCommandFor;
pub const handlerFor = command_table.handlerFor;
pub const DEFAULT_DRIFT_TOLERANCE_PCT = commands.DEFAULT_DRIFT_TOLERANCE_PCT;
pub const buildSysctlDaemonCmd = commands.buildSysctlDaemonCmd;

pub fn main(init: std.process.Init.Minimal) void {
    // 错误一律归一到契约退出码：旧实现 `main() !void` 逃逸时由 runtime 返回 1，
    // 脚本无法区分“用法错 / 降级 / 内部异常”。
    runMain(init) catch |err| {
        if (g_json_mode) {
            views.printJsonError("cli", "internal_error", @errorName(err), 0, EXIT_DEGRADED);
        } else {
            out.err("错误: 执行失败: {s}\n", .{@errorName(err)});
        }
        std.process.exit(EXIT_DEGRADED);
    };
}

fn runMain(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;
    const args = try init.args.toSlice(allocator);
    defer allocator.free(args);

    // 帮助文本的命令清单段来自 COMMANDS（唯一来源）：分配失败退回静态头部
    usage_text = buildUsageText(allocator) catch USAGE_FALLBACK;

    // 阈值覆盖必须在任何视图判定前生效：默认值不变，只允许显式 env 调整。
    _ = thresholds.applyEnvOverrides();

    if (args.len <= 1) {
        // 裸调用视为用法错误（帮助请用 -h/--help）：否则脚本误以为命令执行成功
        printUsage();
        std.process.exit(EXIT_USAGE);
    }

    var opts: RuntimeOpts = .{};
    var subcmd: ?[]const u8 = null;
    var subcmd_idx: usize = 0;
    // 上一个 token 是 `--drift-tolerance`（空格分隔写法），本轮这个 token 是它的取值。
    var drift_value_wanted = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            out.print("zlstack-cli v{s} (ABI v{d}.{d}.{d})\n", .{
                CLI_VERSION,
                abi.metadata.version.major,
                abi.metadata.version.minor,
                abi.metadata.version.patch,
            });
            return;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--sock")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.sock_path = args[i];
                opts.sock_explicit = true;
            } else {
                out.err("错误: {s} 需要指定套接字路径\n", .{arg});
                std.process.exit(EXIT_USAGE);
            }
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--json")) {
            opts.is_json = true;
            g_json_mode = true;
        } else if (std.mem.eql(u8, arg, "--pretty")) {
            opts.pretty_json = true;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            opts.no_color = true;
            opts.color_mode = .never;
        } else if (std.mem.eql(u8, arg, "--color")) {
            if (i + 1 < args.len) {
                i += 1;
                const mode = args[i];
                if (std.mem.eql(u8, mode, "auto")) {
                    opts.color_mode = .auto;
                } else if (std.mem.eql(u8, mode, "always")) {
                    opts.color_mode = .always;
                } else if (std.mem.eql(u8, mode, "never")) {
                    opts.color_mode = .never;
                    opts.no_color = true;
                } else {
                    out.err("错误: --color 仅支持 auto|always|never\n", .{});
                    std.process.exit(EXIT_USAGE);
                }
            } else {
                out.err("错误: --color 需要指定模式 (auto|always|never)\n", .{});
                std.process.exit(EXIT_USAGE);
            }
        } else if (std.mem.eql(u8, arg, "--count")) {
            if (i + 1 < args.len) {
                i += 1;
                const parsed = std.fmt.parseInt(u32, args[i], 10) catch null;
                if (parsed == null or parsed.? == 0) {
                    out.err("错误: --count 需要指定正整数\n", .{});
                    std.process.exit(EXIT_USAGE);
                }
                opts.count = parsed;
            } else {
                out.err("错误: --count 需要指定次数\n", .{});
                std.process.exit(EXIT_USAGE);
            }
        } else if (std.mem.eql(u8, arg, "--watch")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.watch_interval_sec = std.fmt.parseInt(u32, args[i], 10) catch null;
                if (opts.watch_interval_sec == null or opts.watch_interval_sec.? == 0) {
                    out.err("错误: --watch 需要指定正整数秒数\n", .{});
                    std.process.exit(EXIT_USAGE);
                }
            } else {
                out.err("错误: --watch 需要指定秒数\n", .{});
                std.process.exit(EXIT_USAGE);
            }
        } else if (std.mem.eql(u8, arg, "--latency-file")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.latency_file = args[i];
            } else {
                out.err("错误: --latency-file 需要指定文件路径\n", .{});
                std.process.exit(EXIT_USAGE);
            }
        } else if (std.mem.eql(u8, arg, "--raw")) {
            opts.raw_mode = true;
        } else if (std.mem.eql(u8, arg, "--pager")) {
            opts.pager = true;
        } else if (std.mem.eql(u8, arg, "--no-pager")) {
            opts.pager = false;
        } else if (std.mem.eql(u8, arg, "--ascii")) {
            opts.ascii_bar = true;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            if (i + 1 < args.len) {
                i += 1;
                const parsed = std.fmt.parseInt(u32, args[i], 10) catch null;
                if (parsed == null or parsed.? == 0) {
                    out.err("错误: --timeout 需要指定正整数毫秒数\n", .{});
                    std.process.exit(EXIT_USAGE);
                }
                opts.timeout_ms = parsed.?;
            } else {
                out.err("错误: --timeout 需要指定毫秒数\n", .{});
                std.process.exit(EXIT_USAGE);
            }
        } else if (std.mem.eql(u8, arg, "--output")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.output_file = args[i];
            } else {
                out.err("错误: --output 需要指定文件路径\n", .{});
                std.process.exit(EXIT_USAGE);
            }
        } else if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
            opts.force_output = true;
        } else if (std.mem.eql(u8, arg, "--watch-diff")) {
            opts.watch_diff = true;
        } else if (std.mem.eql(u8, arg, "--limit")) {
            if (i + 1 >= args.len) {
                out.err("错误: --limit 需要指定条数\n", .{});
                std.process.exit(EXIT_USAGE);
            }
            i += 1;
            const parsed = std.fmt.parseInt(usize, args[i], 10) catch null;
            if (parsed == null or parsed.? == 0) {
                out.err("错误: --limit 需要正整数\n", .{});
                std.process.exit(EXIT_USAGE);
            }
            opts.ss_limit = parsed;
        } else if (std.mem.eql(u8, arg, "--state")) {
            if (i + 1 >= args.len) {
                out.err("错误: --state 需要指定状态（如 ESTAB）\n", .{});
                std.process.exit(EXIT_USAGE);
            }
            i += 1;
            opts.ss_state = args[i];
        } else if (std.mem.eql(u8, arg, "--sort")) {
            if (i + 1 >= args.len) {
                out.err("错误: --sort 需要指定键（recvq|sendq|port|state）\n", .{});
                std.process.exit(EXIT_USAGE);
            }
            i += 1;
            opts.ss_sort = args[i];
        } else if (subcmd == null) {
            subcmd = arg;
            subcmd_idx = i;
        } else if (handlerFor(subcmd.?) == .stats) {
            // 走到这里说明该 token 不是全局选项（全局选项连同取值都在上面分支里
            // 用 i += 1 吞掉了），因此它是 stats 的位置参数——必须当场裁决。
            const name = subcmd.?;
            if (!isStatsSubArg(arg, &drift_value_wanted)) {
                out.err("错误: {s} 不接受参数 {s}\n  可用子参数: --verify-shm、--drift-tolerance <pct>\n", .{ name, arg });
                std.process.exit(EXIT_USAGE);
            }
        }
    }

    const cmd = subcmd orelse {
        printUsage();
        std.process.exit(EXIT_USAGE);
    };

    // 增量与过滤选项的作用域必须显式裁决：静默忽略等于让调用方以为条件已生效
    if (drift_value_wanted) {
        out.err("错误: --drift-tolerance 缺少取值（百分比，如 --drift-tolerance 0.5）\n", .{});
        std.process.exit(EXIT_USAGE);
    }
    if (opts.watch_diff) {
        if (opts.watch_interval_sec == null) {
            out.err("错误: --watch-diff 必须配合 --watch 使用\n", .{});
            std.process.exit(EXIT_USAGE);
        }
        if (!opts.is_json) {
            out.err("错误: --watch-diff 需要 -j（增量按结构化字段对齐，文本表无法逐字段比对）\n", .{});
            std.process.exit(EXIT_USAGE);
        }
    }
    if (opts.ss_limit != null or opts.ss_state != null or opts.ss_sort.len > 0) {
        if (handlerFor(cmd) != .ss) {
            out.err("错误: --limit/--state/--sort 仅适用于 ss 子命令（当前: {s}）\n", .{cmd});
            std.process.exit(EXIT_USAGE);
        }
    }
    // 排序键笔误必须当场拦下：`--sort recv_q` 若退化成原序，读起来像「已按积压排序」
    const sort_probe = views.SsSelector{ .sort = opts.ss_sort };
    if (sort_probe.sortKey() == null) {
        out.err("错误: --sort 未知键 '{s}'，可选: recvq | sendq | port | state\n", .{opts.ss_sort});
        std.process.exit(EXIT_USAGE);
    }

    // --count 只对 --watch 有意义；静默忽略会让脚本误以为“只跑 N 次”而实际跑无限次
    if (opts.count != null and opts.watch_interval_sec == null) {
        out.err("错误: --count 必须配合 --watch 使用\n", .{});
        std.process.exit(EXIT_USAGE);
    }

    // 套接字解析：显式 -s 严格使用该路径（绝不回退）；
    // 未指定时探测默认候选列表，选中首个可达套接字。
    const resolved = resolveSockPath(allocator, opts.sock_path, opts.sock_explicit) orelse opts.sock_path;

    // --output 先行：颜色自动探测必须针对**真实数据输出 fd**（文件时自动关色），
    // 而不是 stderr，否则日志文件会被写入 ANSI 转义码。
    if (opts.output_file) |path| {
        if (!openOutputFile(path, opts.force_output)) {
            const e = client.lastErrno();
            if (e == .EXIST) {
                out.err("错误: 输出文件已存在且非空: {s}\n      默认拒绝截断（等价 shell noclobber）；确认覆盖请加 --force\n", .{path});
            } else {
                out.err("错误: 无法打开输出文件 {s}: {s}（errno={d}）\n", .{ path, client.describeFileErrno(e), @intFromEnum(e) });
            }
            std.process.exit(EXIT_USAGE);
        }
    }
    format.configureColor(opts.color_mode, out.isTty());

    // P0#5: 设置连接超时
    client.setConnectTimeout(opts.timeout_ms);

    // P3#23: ASCII 模式：进度条在渲染处换字符，状态/绘制符号在输出出口统一收口
    // （后者不可能靠 80 多个字面量逐个改条件表达式，见 output.zig）。
    if (opts.ascii_bar) {
        format.setAsciiBarMode(true);
        out.setAsciiMode(true);
    }

    // P2 #14: --pretty JSON 美化缩进
    if (opts.pretty_json) {
        views.setPrettyJson(true);
    }

    // --watch / --count 与 SIGINT/SIGTERM：信号只用单一原子标志，避免优化后死循环
    if (opts.watch_interval_sec != null) installStopHandlers();

    // watch 模式：循环执行子命令，间隔睡眠（--count 限定轮次，0/未指定=无限）
    if (opts.watch_interval_sec) |interval| {
        var mode_buf: [32]u8 = undefined;
        views.setSampleMode(std.fmt.bufPrint(&mode_buf, "watch/{d}s", .{interval}) catch "watch");
        var iteration: u32 = 0;
        // --watch-diff：本轮不刷屏，只报「相对上一轮动了哪些字段」
        var differ: ?watch_diff.State = if (opts.watch_diff) watch_diff.State.init(allocator) else null;
        defer if (differ) |*st| st.deinit();
        while (!g_signal_received.load(.monotonic)) {
            iteration += 1;
            // 每轮重新解析：缓存只在「本轮确实拿到过数据」时保留
            const iter_sock = resolveSockPath(allocator, opts.sock_path, opts.sock_explicit) orelse resolved;
            if (differ) |*st| {
                renderWatchDiff(st, allocator, cmd, iter_sock, args, subcmd_idx, opts) catch |err| {
                    views.recordViewFailure();
                    out.err("错误: 执行 {s} 失败: {any}\n", .{ cmd, err });
                };
            } else {
                dispatchWithPager(allocator, cmd, iter_sock, args, subcmd_idx, opts) catch |err| {
                    out.err("错误: 执行 {s} 失败: {any}\n", .{ cmd, err });
                };
            }
            // 本轮一个成功查询都没有 → 路径很可能已失效，下一轮重新探测候选
            if (views.queryRoundAllFailed()) invalidateSockPathCache();
            if (g_signal_received.load(.monotonic)) break;
            if (opts.count) |limit| if (iteration >= limit) break;
            out.err("\n{s}--- 第 {d} 轮完成，下次刷新在 {d}s 后 (Ctrl+C 退出) ---{s}\n", .{
                format.ansi(.dim),
                iteration,
                interval,
                format.ansi(.reset),
            });
            sleepSeconds(interval);
        }
        finalizeOutput(opts);
        // Ctrl+C/SIGTERM 是运维主动停止，不算失败；否则按最后一轮健康度定退出码
        if (g_signal_received.load(.monotonic)) std.process.exit(EXIT_OK);
        finishWithQueryHealth();
    }

    dispatchWithPager(allocator, cmd, resolved, args, subcmd_idx, opts) catch |err| {
        out.err("错误: 执行 {s} 失败: {any}\n", .{ cmd, err });
        std.process.exit(EXIT_DEGRADED);
    };
    finalizeOutput(opts);
    finishWithQueryHealth();
}

/// 覆盖保护判定（作用于**已经打开的 fd** 的 statx 结果）：仅当目标是常规文件且非空
/// 时拒绝截断。旧实现是先 statx(路径) 再 open(O_TRUNC)：两条 syscall 之间文件可能被
/// 他人创建/写入（TOCTOU），预检结论对真正要写的 inode 已不成立。
fn needsOverwriteProtection(st: std.os.linux.Statx) bool {
    // /dev/null、/dev/stdout、FIFO 等特殊目标不受覆盖保护约束（否则重定向惯用法被打断）
    if (st.mask.TYPE and (st.mode & std.os.linux.S.IFMT) != std.os.linux.S.IFREG) return false;
    if (st.mask.SIZE) return st.size > 0;
    return true; // 拿不到 size：保守拒绝截断
}

/// 打开 --output 文件并接管数据通道。
/// 覆盖保护：目标为已存在的非空文件时，不显式 --force 绝不 TRUNC（旧实现无条件截断，
/// 拼写错误的路径会静默清空运维已有采样/日志）。
pub fn openOutputFile(path: []const u8, force: bool) bool {
    var path_buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintZ(&path_buf, "{s}", .{path}) catch {
        client.setLastErrno(.NAMETOOLONG);
        return false;
    };
    // 先**不带 TRUNC** 打开，再对拿到的 fd 做 statx(AT_EMPTY_PATH)：
    // 覆盖保护的判定对象就是真正要写的那个 inode，天然消除预检/打开之间的竞态窗口。
    const fd = std.os.linux.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true }, 0o644);
    const e = std.os.linux.errno(fd);
    if (e != .SUCCESS) {
        client.setLastErrno(e);
        return false;
    }
    const h: std.os.linux.fd_t = @intCast(fd);

    var st = std.mem.zeroes(std.os.linux.Statx);
    const stat_e = std.os.linux.errno(std.os.linux.statx(h, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st));
    if (stat_e != .SUCCESS) {
        _ = std.os.linux.close(h);
        client.setLastErrno(stat_e);
        return false;
    }
    if (needsOverwriteProtection(st) and !force) {
        _ = std.os.linux.close(h);
        client.setLastErrno(.EXIST);
        return false;
    }
    // 显式 --force 才截断；特殊设备（size=0）不须要 TRUNC
    if (needsOverwriteProtection(st)) {
        const tr_e = std.os.linux.errno(std.os.linux.ftruncate(h, 0));
        if (tr_e != .SUCCESS) {
            _ = std.os.linux.close(h);
            client.setLastErrno(tr_e);
            return false;
        }
    }
    out.setFd(h);
    return true;
}

/// 收尾：重定向到文件时在 stderr 回报写入字节数（不污染文件内容）。
fn finalizeOutput(opts: RuntimeOpts) void {
    if (opts.output_file) |path| {
        out.err("已写入 {s}（{d} 字节）\n", .{ path, out.bytesWritten() });
    }
}

/// 根据遥测查询健康度决定退出码：
///   0 = 全部成功；3 = 部分视图降级（含响应被截断）；2 = daemon 不可达（全部失败）。
fn finishWithQueryHealth() noreturn {
    const h = views.queryHealth();
    if (h.truncated > 0) {
        out.err("警告: {d} 个响应超过 4MiB/总时长预算被截断，视图尾部数据不完整\n", .{h.truncated});
    }
    if (h.failed == 0 and h.truncated == 0) std.process.exit(EXIT_OK);
    if (h.ok > 0) {
        if (g_json_mode) {
            views.printJsonErrorStderr("telemetry", "degraded", "partial telemetry failure", 0, EXIT_DEGRADED);
        }
        out.err("警告: {d}/{d} 个遥测查询失败，部分视图数据不可信（退出码 {d}）\n", .{ h.failed, h.ok + h.failed, EXIT_DEGRADED });
        if (h.not_ready > 0) {
            out.err("  成因: 其中 {d} 次是 daemon 回「runtime not initialized」——zlstackd 已起但第一个 App 尚未注册\n", .{h.not_ready});
        }
        if (h.unknown_cmd > 0) {
            out.err("  成因: 其中 {d} 次是 daemon 回「Unknown command」——该命令在此 daemon 上不存在，对应节不是实测值\n", .{h.unknown_cmd});
        }
        std.process.exit(EXIT_DEGRADED);
    }
    // 全部失败也要分清是「连不上」还是「连上了但没数据」：前者的动作是查进程，
    // 后者的动作是等应用注册。把两者合成一句「daemon 不可达」会把 oncall 引向错误方向。
    if (h.not_ready > 0) {
        if (g_json_mode) {
            views.printJsonError("telemetry", "runtime_not_initialized", "daemon reachable but runtime is not initialized", 0, EXIT_DAEMON_UNREACHABLE);
        } else {
            out.err("错误: daemon 可达但 runtime 未初始化（{d} 个查询全部回未就绪横幅），退出码 {d}：实例没挂，是还没有遥测可读\n", .{
                h.not_ready, EXIT_DAEMON_UNREACHABLE,
            });
        }
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    }
    if (h.unknown_cmd > 0) {
        if (g_json_mode) {
            views.printJsonError("telemetry", "unknown_command", "daemon does not implement the requested command", 0, EXIT_DAEMON_UNREACHABLE);
        } else {
            out.err("错误: daemon 可达但拒答这些命令（{d} 个查询全部回「Unknown command」），退出码 {d}：多为 daemon 版本旧于 CLI，先核对 zlstackd --version\n", .{
                h.unknown_cmd, EXIT_DAEMON_UNREACHABLE,
            });
        }
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    }
    // 走到这一步只剩「连不上 / IO 失败」这一类，errno 就是把方向钉死的最后一位：
    // ENOENT=路径不存在；ECONNREFUSED=文件在但无人监听（测试套件重跑后留下的孤儿 socket，
    // daemon 本体往往还活着）；EACCES=权限。只说「不可达」会把这三种引向同一个错误动作。
    const last_e = client.lastErrno();
    if (g_json_mode) {
        views.printJsonError("telemetry", "daemon_unreachable", client.describeErrno(last_e), @intFromEnum(last_e), EXIT_DAEMON_UNREACHABLE);
    } else {
        out.err("错误: daemon 不可达（{d} 个查询全部失败），退出码 {d}——{s}（errno={d}）\n", .{
            h.failed, EXIT_DAEMON_UNREACHABLE, client.describeErrno(last_e), @intFromEnum(last_e),
        });
    }
    std.process.exit(EXIT_DAEMON_UNREACHABLE);
}

fn sleepSeconds(seconds: u32) void {
    var req: std.os.linux.timespec = .{ .sec = @intCast(seconds), .nsec = 0 };
    var rem: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
    while (true) {
        const rc = std.os.linux.nanosleep(&req, &rem);
        if (rc == 0) return;
        if (std.os.linux.errno(rc) != .INTR) return;
        req = rem;
    }
}

/// P3#17: Bash completion 脚本（子命令列表由 COMMANDS 表生成，避免双维护）
/// SIGINT/SIGTERM 全局标志：原子量，避免优化后循环读到陈旧值。
var g_signal_received = std.atomic.Value(bool).init(false);

fn stopHandler(_: std.os.linux.SIG) callconv(.c) void {
    g_signal_received.store(true, .monotonic);
}

/// 注册 SIGINT + SIGTERM，watch 模式下可优雅退出。
fn installStopHandlers() void {
    const act = std.os.linux.Sigaction{
        .handler = .{ .handler = stopHandler },
        .mask = std.os.linux.sigset_t{0},
        .flags = 0, // 不设 SA_RESTART：nanosleep 需被中断以快速响应退出
    };
    _ = std.os.linux.sigaction(std.os.linux.SIG.INT, &act, null);
    _ = std.os.linux.sigaction(std.os.linux.SIG.TERM, &act, null);
}

/// 仅把完整的结构化样本交给增量引擎。
pub fn renderWatchDiff(
    st: *watch_diff.State,
    allocator: std.mem.Allocator,
    cmd: []const u8,
    resolved: []const u8,
    args: []const []const u8,
    subcmd_idx: usize,
    opts: RuntimeOpts,
) !void {
    try out.beginCapture(allocator);
    const result = dispatchCommand(allocator, cmd, resolved, args, subcmd_idx, opts);
    const captured = out.endCapture();
    defer if (captured) |bytes| allocator.free(bytes);
    try result;

    const health = views.queryHealth();
    if (health.failed != 0 or health.truncated != 0) {
        out.err("[watch-diff] 本轮遥测不完整，基线保持不变\n", .{});
        return;
    }
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, captured orelse return error.CaptureFailed, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSnapshot;
    const envelope = parsed.value.object;
    const schema = envelope.get("schema") orelse return error.InvalidSnapshot;
    const truncated = envelope.get("truncated") orelse return error.InvalidSnapshot;
    if (schema != .string or !std.mem.eql(u8, schema.string, "zlstack.cli/v1") or
        truncated != .bool or truncated.bool) return error.InvalidSnapshot;
    const data = envelope.get("data") orelse return error.InvalidSnapshot;
    if (data != .object or data.object.contains("error") or data.object.contains("_parse_error")) return error.InvalidSnapshot;

    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return error.ClockFailed;
    try watch_diff.renderRound(st, data, .{
        .sock = resolved,
        .pid = views.instanceIdentity().pid,
        .monotonic_ns = @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec)),
    }, WATCH_DIFF_LIMIT);
}

/// 执行一轮命令：--pager 且为文本模式时先捕获输出，再交给 $PAGER 分页。
/// JSON / 重定向 / 非 TTY 场景自动降级为直出（分页会破坏管道与文件语义）。
fn dispatchWithPager(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    resolved: []const u8,
    args: []const []const u8,
    subcmd_idx: usize,
    opts: RuntimeOpts,
) !void {
    const use_pager = opts.pager and !opts.is_json and opts.output_file == null and out.isTty();
    if (!use_pager) {
        try dispatchCommand(allocator, cmd, resolved, args, subcmd_idx, opts);
        return;
    }

    try out.beginCapture(allocator);
    const result = dispatchCommand(allocator, cmd, resolved, args, subcmd_idx, opts);
    const captured = out.endCapture();
    if (captured) |text| {
        defer allocator.free(text);
        if (runPager(text)) return;
        out.print("{s}", .{text});
    }
    try result;
}

/// 把文本交给 $PAGER（默认 less -R）；无法启动分页器时返回 false，由调用方直出。
fn runPager(bytes: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const allocator = std.heap.c_allocator;

    // PAGER 可以带任意多个参数（如 `less -R -F -X`）：旧实现固定 4 槽并把多余参数
    // 静默丢掉，用户改 PAGER 却看不到任何反馈。
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    if (std.c.getenv("PAGER")) |pager_env| {
        var it = std.mem.tokenizeAny(u8, std.mem.span(pager_env), " \t");
        while (it.next()) |tok| {
            argv.append(allocator, tok) catch return false;
        }
    }
    if (argv.items.len == 0) {
        argv.append(allocator, "less") catch return false;
    }
    // less 默认不解释 ANSI，需 -R；其他分页器按用户自己的 PAGER 参数走
    if (argv.items.len == 1 and std.mem.endsWith(u8, argv.items[0], "less")) {
        argv.append(allocator, "-R") catch return false;
    }

    // 分页器提前退出（如 less 按 q）会关闭管道；忽略 SIGPIPE 以免整个 CLI 被杀。
    // 但必须在子进程结束后恢复原处置：CLI 之后还要往 --output 文件/管道写，
    // 留着 SIG_IGN 会把后续写失败的语义从「EPIPE 可见」变成「进程硬扛Broken pipe」。
    const ign = std.os.linux.Sigaction{
        .handler = .{ .handler = std.os.linux.SIG.IGN },
        .mask = std.os.linux.sigset_t{0},
        .flags = 0,
    };
    var old_sigpipe: std.os.linux.Sigaction = std.mem.zeroes(std.os.linux.Sigaction);
    _ = std.os.linux.sigaction(std.os.linux.SIG.PIPE, &ign, &old_sigpipe);
    defer _ = std.os.linux.sigaction(std.os.linux.SIG.PIPE, &old_sigpipe, null);

    var child = std.process.spawn(io, .{ .argv = argv.items, .stdin = .pipe }) catch return false;
    if (child.stdin) |stdin| {
        stdin.writeStreamingAll(io, bytes) catch {
            swallowed.note(.child_stdin);
        };
        stdin.close(io);
        child.stdin = null;
    }
    _ = child.wait(io) catch {
        swallowed.note(.child_wait);
    };
    return true;
}

/// 子命令分发：将命令路由到对应的视图函数。
fn dispatchCommand(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    resolved: []const u8,
    args: []const []const u8,
    subcmd_idx: usize,
    opts: RuntimeOpts,
) !void {
    const is_json = opts.is_json;

    // 每次 dispatch：健康度计数从零开始；缓存只在本轮有效（watch 不得复用陈数据）
    views.resetQueryHealth();
    views.resetQueryCache();
    views.enableQueryCache();

    // 实例身份：-j 输出必须能溯源到具体 daemon（探测失败不计入健康度）。
    // 文本模式也探测：daemon 下发的 MgmtSchema 与 CLI 期望不一致时必须告警（跨仓漂移）。
    views.setInstanceSock(resolved);
    views.probeInstanceIdentity(allocator, resolved);

    // P0#4: --raw 模式 — 直接输出 daemon 原始响应，不经渲染
    if (opts.raw_mode) {
        try executeRaw(allocator, cmd, resolved, args, subcmd_idx);
        return;
    }

    // 路由单一来源：COMMANDS 表的 handler 字段（别名由 findCommand 归一）。
    // switch 对 Handler 穷举：新增 enum 分支忘接视图 = 编译错误，不靠人工对照 if-else 链。
    const handler = handlerFor(cmd) orelse {
        out.err("未知子命令: {s}\n\n", .{cmd});
        printUsage();
        std.process.exit(EXIT_USAGE);
    };
    switch (handler) {
        .top => try views.renderTop(allocator, resolved, is_json, opts.latency_file),
        .flow => try views.renderNic(allocator, resolved, is_json),
        .latency => try views.renderLatency(allocator, resolved, is_json, opts.latency_file),
        .pipeline => try views.renderPipeline(allocator, resolved, is_json),
        .tx => try views.renderTx(allocator, resolved, is_json),
        .drop => try views.renderDrop(allocator, resolved, is_json),
        .capacity => try views.renderCapacity(allocator, resolved, is_json),
        .ss => try views.renderSs(allocator, resolved, is_json, ssSelector(opts)),
        .workers => try views.renderWorkers(allocator, resolved, is_json),
        .io_plane => try views.renderIoPlane(allocator, resolved, is_json),
        .log_level => try commands.executeLogLevel(allocator, resolved, args[subcmd_idx + 1 ..], is_json),
        .sysctl => try commands.executeSysctl(allocator, resolved, args[subcmd_idx + 1 ..], is_json),
        .diag_latency => try views.runDiagLatency(allocator, resolved, is_json),
        .diag_drop => try views.runDiagDrop(allocator, resolved, is_json),
        .diag_capacity => try views.runDiagCapacity(allocator, resolved, is_json),
        .conn_stats => try views.renderConnStats(allocator, resolved, is_json),
        .ring_depth => try views.renderRingDepth(allocator, resolved, is_json),
        .bpf_state => try views.renderBpfState(allocator, resolved, is_json),
        .cc_stats => try views.renderCcStats(allocator, resolved, is_json),
        .stats => try commands.executeStats(allocator, resolved, args[subcmd_idx + 1 ..], is_json),
        .all => try executeAll(allocator, resolved, is_json, opts.latency_file),
        .mirror => try commands.executeMirror(allocator, resolved, args[subcmd_idx + 1 ..], is_json),
        .dump_parse => try dump_parser.executeDumpParse(allocator, args[subcmd_idx + 1 ..], is_json),
        .doctor => try views.renderDoctor(allocator, resolved, is_json, opts.latency_file, statsPathOrDefault()),
        .completion => {
            // P3#17: 输出 shell completion 脚本
            const shell = if (args.len > subcmd_idx + 1) args[subcmd_idx + 1] else "bash";
            if (args.len > subcmd_idx + 2 or !(std.mem.eql(u8, shell, "bash") or std.mem.eql(u8, shell, "zsh") or std.mem.eql(u8, shell, "fish"))) {
                out.err("错误: completion 只接受一个 shell 参数：bash|zsh|fish（当前: {s}）\n", .{shell});
                std.process.exit(EXIT_USAGE);
            }
            if (std.mem.eql(u8, shell, "zsh")) {
                const script = buildZshCompletion(allocator) catch {
                    out.err("错误: 生成 zsh 补全脚本失败（内存分配不可用）\n", .{});
                    std.process.exit(EXIT_DEGRADED);
                };
                defer allocator.free(script);
                out.print("{s}", .{script});
            } else if (std.mem.eql(u8, shell, "fish")) {
                const script = buildFishCompletion(allocator) catch {
                    out.err("错误: 生成 fish 补全脚本失败（内存分配不可用）\n", .{});
                    std.process.exit(EXIT_DEGRADED);
                };
                defer allocator.free(script);
                out.print("{s}", .{script});
            } else {
                // 子命令列表从 COMMANDS 表生成，与 usage/raw 映射同源
                const list: ?[]u8 = commandListAlloc(allocator) catch null;
                defer if (list) |l| allocator.free(l);
                out.print("{s}", .{completions.bash_completion_head});
                out.print("{s}", .{list orelse ""});
                out.print("{s}", .{completions.bash_completion_tail});
            }
        },
    }
}

/// RuntimeOpts 里的 ss 选项 → 视图侧选择子（字段分离是为了让全局解析保持简单）。
fn ssSelector(opts: RuntimeOpts) views.SsSelector {
    return .{ .limit = opts.ss_limit, .state = opts.ss_state, .sort = opts.ss_sort };
}

/// daemon `log set-level` 只认这四个值。
/// 关键：zlstack 侧对不认识的级别仍会回显“Log level set to X”但不生效，
/// 因此级别必须先在 CLI 校验（fail-closed），不能把 daemon 回显当事实。
/// doctor：stats.bin 路径（支持 STATS_BIN 环境变量覆盖，与 zlstat-bin 一致）。
fn statsPathOrDefault() []const u8 {
    if (std.c.getenv("STATS_BIN")) |p| {
        const span = std.mem.span(p);
        if (span.len > 0) return span;
    }
    return @import("os_paths.zig").stats_bin_fallback;
}

/// P0#4: --raw 模式实现 — 直接查询 daemon 并输出原始响应
pub fn executeRaw(allocator: std.mem.Allocator, cmd: []const u8, sock_path: []const u8, args: []const []const u8, subcmd_idx: usize) !void {
    // 映射子命令 → daemon 查询命令（单一来源：COMMANDS 表的 raw 字段）
    const daemon_cmd: []const u8 = if (std.mem.eql(u8, cmd, "mirror")) blk: {
        if (args.len > subcmd_idx + 1) {
            const sub = args[subcmd_idx + 1];
            if (std.mem.eql(u8, sub, "on") or std.mem.eql(u8, sub, "enable") or std.mem.eql(u8, sub, "start")) break :blk "mirror on";
            if (std.mem.eql(u8, sub, "off") or std.mem.eql(u8, sub, "disable") or std.mem.eql(u8, sub, "stop")) break :blk "mirror off";
        }
        break :blk "mirror status";
    } else if (std.mem.eql(u8, cmd, "log-level")) blk: {
        // 写命令的 raw 形式需要带参数；级别同样先验（daemon 对非法级别会回显但不生效）
        const level = if (args.len > subcmd_idx + 1) args[subcmd_idx + 1] else "";
        if (!isValidLogLevel(level)) {
            out.err("错误: --raw log-level 需要合法级别: err | warn | info | debug（当前: '{s}'）\n", .{level});
            std.process.exit(EXIT_USAGE);
        }
        break :blk std.fmt.allocPrint(allocator, "log set-level {s}", .{level}) catch "log set-level info";
    } else if (std.mem.eql(u8, cmd, "sysctl")) blk: {
        break :blk buildSysctlDaemonCmd(allocator, args[subcmd_idx + 1 ..]) orelse "sysctl list";
    } else rawCommandFor(cmd) orelse {
        out.err("错误: --raw 模式不支持子命令 '{s}'，请使用非 raw 模式\n", .{cmd});
        std.process.exit(EXIT_USAGE);
    };

    if (views.queryUds(allocator, sock_path, daemon_cmd)) |resp| {
        defer allocator.free(resp);
        if (std.mem.trim(u8, resp, " \r\n").len == 0) {
            // 空响应 = daemon 不认识该子命令（如 conn-stats/cc-stats），不得静默成功
            out.err("错误: daemon 对 '{s}' 返回空响应（子命令未实现或运行时不符），--raw 模式无法输出\n", .{daemon_cmd});
            std.process.exit(EXIT_DEGRADED);
        }
        out.print("{s}", .{resp});
    } else {
        const e = client.lastErrno();
        out.err("错误: daemon 不可达 ({s})——{s}（errno={d}）\n", .{ sock_path, client.describeErrno(e), @intFromEnum(e) });
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    }
}

// P2#13: resolveSockPath 结果缓存，避免 --watch 模式下每次循环重复探测
var cached_resolved_path: ?[]const u8 = null;

/// 作废 socket 缓存：`--watch` 是长驻进程，daemon 重启后可能换了 sock 路径
/// （或从 /var/run 迁到 /tmp）。旧实现缓存一旦建立就永不重探，监控会一直连旧路径
/// 并把「连不上」报成「实例挂了」。
fn invalidateSockPathCache() void {
    cached_resolved_path = null;
}

/// 该路径是否真是管理面：`/tmp/zlstack.sock` 与 App IPC socket 存在同名共存风险，
/// 光看「能 connect」区分不了两者。判据用 `show info` 里的管理面专属键
/// （MgmtSchema / Kernel / Pid 任一），而不是「有响应」。
fn looksLikeMgmtPlane(allocator: std.mem.Allocator, path: []const u8) bool {
    const resp = views.queryUds(allocator, path, "show info") orelse return false;
    defer allocator.free(resp);
    return std.mem.indexOf(u8, resp, "MgmtSchema") != null or
        std.mem.indexOf(u8, resp, "Kernel") != null or
        std.mem.indexOf(u8, resp, "Pid") != null;
}

/// 解析实际使用的套接字路径：显式 -s 严格探测该路径（用户说了算，不做身份判定）；
/// 默认时按候选顺序探测，优先「能连上且确实是管理面」的那个。
/// 全部不可达时返回 null（各视图输出 fail-closed 告警）。
fn resolveSockPath(allocator: std.mem.Allocator, requested: []const u8, explicit: bool) ?[]const u8 {
    if (cached_resolved_path) |cached| {
        return cached;
    }
    if (explicit) {
        var c = client.Client.connect(allocator, requested) catch return null;
        c.deinit();
        cached_resolved_path = requested;
        return requested;
    }
    var c = client.Client.connect(allocator, DEFAULT_SOCK_PATH) catch return null;
    c.deinit();
    if (!looksLikeMgmtPlane(allocator, DEFAULT_SOCK_PATH)) return null;
    cached_resolved_path = DEFAULT_SOCK_PATH;
    return DEFAULT_SOCK_PATH;
}

/// stats 的子参数白名单：`--verify-shm` 与 `--drift-tolerance[= ]<pct>`。
/// 旧实现只认 `--verify-shm`、其余一律静默忽略：`--verify-shmm` 拼错一个字母就退化成
/// 「没做对账但看起来做了」，`--drift-tolerance 0.5` 也会被当作无效选项丢掉。
/// value_wanted 记录「上一个 token 是空格分隔写法的 --drift-tolerance」：那个取值
/// token 本身不是选项，合法性由 parseDriftTolerance 裁决。
fn isStatsSubArg(arg: []const u8, value_wanted: *bool) bool {
    if (value_wanted.*) {
        value_wanted.* = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--verify-shm")) return true;
    if (std.mem.eql(u8, arg, "--drift-tolerance")) {
        value_wanted.* = true;
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--drift-tolerance=")) {
        // 等号写法但取值为空：下游 parseDriftTolerance 只在 --verify-shm 路径里跑，
        // 这里不拦就会「静默按默认容差」，与拼错选项名同病。
        return arg.len > "--drift-tolerance=".len;
    }
    return false;
}

/// 8. Prometheus 标准指标与 SHM 交叉对账 (stats)
/// 子参数合法性在参数解析循环里当场裁决（见 isStatsSubArg），这里只消费。
// stats.bin 的字节布局定义收口在 src/shm_stats.zig（CLI 侧唯一副本 + 编译期布局断言）。
// 旧实现在此处放一份 extern struct、doctor.zig 再手写一遍 `bytes[4..6]` 偏移：abi 一变
// 只会改其中一处，另一处静默读出错值。

/// 对账默认容差：UDS 实时聚合与 SHM 快照写入存在毫秒级错位，0% 必然误报。
/// 解析 `--drift-tolerance[= ]<pct>`。
/// 固定 1% 一刀切不行：低流量时 1 个包的差就是百分之几十，高流量时真实口径漂移
/// 又远小于 1%，因此容差必须由使用方声明。不可解析的取值回落默认值并显式告警
/// （不静默按 0 处理——0 容差会把所有正常采样判成 drift）。
/// all：非 JSON 模式逐视图渲染；JSON 模式聚合成**单个文档**（便于 jq '.data.views.top'）。
fn executeAll(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool, latency_file: ?[]const u8) !void {
    // fail-closed 前置探测（同时回收响应，避免泄漏）
    if (views.queryUds(allocator, sock_path, "show info")) |probe| {
        allocator.free(probe);
    } else {
        if (is_json) {
            views.printJsonUnreachable("all", sock_path);
        } else {
            views.warnDaemonUnreachable("all-views", sock_path);
        }
        return;
    }

    if (!is_json) {
        out.print("{s}===================================================================================================={s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
        out.print("  {s}{s}zlstack 生产环境全维度健康巡检与诊断审计报告 (Comprehensive Diagnostic Audit Report){s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
        out.print("{s}===================================================================================================={s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

        try views.renderTop(allocator, sock_path, false, latency_file);
        try views.renderNic(allocator, sock_path, false);
        try views.renderPipeline(allocator, sock_path, false);
        try views.renderLatency(allocator, sock_path, false, latency_file);
        try views.renderTx(allocator, sock_path, false);
        try views.renderDrop(allocator, sock_path, false);
        try views.renderCapacity(allocator, sock_path, false);
        try views.renderSs(allocator, sock_path, false, .{});

        out.print("\n{s}━━━ 增强深度诊断 ━━━{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });

        try views.renderConnStats(allocator, sock_path, false);
        try views.renderRingDepth(allocator, sock_path, false);
        try views.renderBpfState(allocator, sock_path, false);
        try views.renderCcStats(allocator, sock_path, false);
        return;
    }

    // JSON：捕获每个视图的信封行，抽取 data 后拼成单个文档
    var agg = std.ArrayList(u8).empty;
    defer agg.deinit(allocator);
    try agg.appendSlice(allocator, "{\"views\":{");
    var first = true;

    try captureView(allocator, &agg, &first, "top", views.renderTop, .{ allocator, sock_path, true, latency_file });
    try captureView(allocator, &agg, &first, "nic", views.renderNic, .{ allocator, sock_path, true });
    try captureView(allocator, &agg, &first, "pipeline", views.renderPipeline, .{ allocator, sock_path, true });
    try captureView(allocator, &agg, &first, "latency", views.renderLatency, .{ allocator, sock_path, true, latency_file });
    try captureView(allocator, &agg, &first, "tx", views.renderTx, .{ allocator, sock_path, true });
    try captureView(allocator, &agg, &first, "drop", views.renderDrop, .{ allocator, sock_path, true });
    try captureView(allocator, &agg, &first, "capacity", views.renderCapacity, .{ allocator, sock_path, true });
    // all 聚合不带过滤：巡检必须看全量，--limit 只属于 ss 单独调用
    try captureView(allocator, &agg, &first, "ss", views.renderSs, .{ allocator, sock_path, true, views.SsSelector{} });
    try captureView(allocator, &agg, &first, "conn-stats", views.renderConnStats, .{ allocator, sock_path, true });
    try captureView(allocator, &agg, &first, "ring-depth", views.renderRingDepth, .{ allocator, sock_path, true });
    try captureView(allocator, &agg, &first, "bpf-state", views.renderBpfState, .{ allocator, sock_path, true });
    try captureView(allocator, &agg, &first, "cc-stats", views.renderCcStats, .{ allocator, sock_path, true });

    try agg.appendSlice(allocator, "}}");
    views.printJsonEnvelope("all", agg.items);
}

/// 在捕获模式下执行一个视图，并把其信封中的 data 拼入聚合文档。
fn captureView(
    allocator: std.mem.Allocator,
    agg: *std.ArrayList(u8),
    first: *bool,
    name: []const u8,
    comptime render_fn: anytype,
    args: anytype,
) !void {
    try out.beginCapture(allocator);
    const result = @call(.auto, render_fn, args);
    const captured = out.endCapture();
    defer if (captured) |c| allocator.free(c);
    try result;

    const data = try extractEnvelopeDataAlloc(allocator, name, captured orelse return error.CaptureFailed);
    defer allocator.free(data);
    if (!first.*) try agg.appendSlice(allocator, ",");
    first.* = false;
    try agg.appendSlice(allocator, "\"");
    try agg.appendSlice(allocator, name);
    try agg.appendSlice(allocator, "\":");
    try agg.appendSlice(allocator, data);
}

/// 从视图信封中抽取 `data` 字段，并用 std.json 解析后重新序列化。
///
/// all -j 要求聚合结果是**单个合法文档**：任一视图输出损坏时不能把原文直接
/// 拼进聚合体（会让整个文档失效且难以定位），改为降级为带 view 名的
/// `_parse_error` 标记，既不破坏文档又能指出问题视图。
pub fn extractEnvelopeDataAlloc(allocator: std.mem.Allocator, view: []const u8, line: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch {
        views.recordViewFailure();
        return std.fmt.allocPrint(allocator, "{{\"_parse_error\":\"envelope_not_json\",\"view\":\"{s}\"}}", .{view});
    };
    defer parsed.deinit();

    const data = (if (parsed.value == .object) parsed.value.object.get("data") else null) orelse {
        views.recordViewFailure();
        return std.fmt.allocPrint(allocator, "{{\"_parse_error\":\"envelope_missing_data\",\"view\":\"{s}\"}}", .{view});
    };
    return std.json.Stringify.valueAlloc(allocator, data, .{});
}

// 引用所有子模块的测试块，确保 zig build test 能发现并运行它们。
test {
    _ = @import("format.zig");
    _ = @import("shm_stats.zig");
    _ = @import("views.zig");
    _ = @import("dump_parser.zig");
    _ = @import("client.zig");
    _ = @import("watch_diff.zig");
    _ = @import("tests/client_uds_test.zig");
    // 全视图渲染冒烟：强制实例化每个 render 函数（Zig 惰性编译下，没被引用的
    // 函数连格式串错误都不会报，曾出现 test 全绿而 build 失败）
    _ = @import("tests/render_smoke.zig");
}

// renderWatchDiff 只被 watch 循环调用：Zig 惰性编译下，`zig build test` 全绿并不
// 代表它能过 `zig build`（历史上正是这个盲区让 exe 构建报错）。取址即可强制语义分析。
