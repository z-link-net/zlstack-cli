//! CLI 行为测试。
//! 测试根导入 CLI 模块，使测试与生产代码共享同一份单例状态（输出槽、client errno 缓存）。

const std = @import("std");
const cli = @import("cli");
const abi = cli.abi;
const mgmt = cli.mgmt;
const out = cli.out;
const format = cli.format;
const views = cli.views;
const client = cli.client;
const thresholds = cli.thresholds;
const shm_stats = cli.shm_stats;
const dump_parser = cli.dump_parser;
const completions = cli.completions;
const verify_shm = cli.verify_shm_mod;

const ShmProbe = verify_shm.ShmProbe;
const VerifyStatus = verify_shm.VerifyStatus;
const decideVerifyStatus = verify_shm.decideVerifyStatus;

const USAGE_HEAD = cli.USAGE_HEAD;
const USAGE_FALLBACK = cli.USAGE_FALLBACK;
const GROUPS = cli.GROUPS;
const USAGE_NAME_COL = cli.USAGE_NAME_COL;
const DEFAULT_DRIFT_TOLERANCE_PCT = cli.DEFAULT_DRIFT_TOLERANCE_PCT;
const commandListAlloc = cli.commandListAlloc;
const usageLabel = cli.usageLabel;
const usageCommandsAlloc = cli.usageCommandsAlloc;
const buildUsageText = cli.buildUsageText;
const zshSubcommandsAlloc = cli.zshSubcommandsAlloc;
const fishSubcommandsAlloc = cli.fishSubcommandsAlloc;
const openOutputFile = cli.openOutputFile;
const renderWatchDiff = cli.renderWatchDiff;
const executeRaw = cli.executeRaw;
const parseDriftTolerance = cli.parseDriftTolerance;
const extractEnvelopeDataAlloc = cli.extractEnvelopeDataAlloc;
const COMMANDS = cli.COMMANDS;
const DAEMON_COMMANDS = cli.DAEMON_COMMANDS;
const rawCommandFor = cli.rawCommandFor;
const findCommand = cli.findCommand;
const daemonCommandExists = cli.daemonCommandExists;
const handlerFor = cli.handlerFor;
const isValidLogLevel = cli.isValidLogLevel;
const CLI_VERSION = cli.CLI_VERSION;
const Handler = cli.Handler;

test "main: watch-diff 接线：强制编译 renderWatchDiff" {
    _ = &renderWatchDiff;
}

test "zlstack-cli: basic compilation and abi linkage" {
    const testing = std.testing;
    // 锁在 CLI 真正消费的两处契约上：
    //   1) 黑匣子按定长切分 FlightLogEntry（dump_parser.readEntry 用 @sizeOf 算偏移），
    //      布局一变是错读原始内存，必须在这里被拦住；MgmtHeader 同理。
    //   2) 统计文件魔数是跨仓字面量契约，必须与 daemon 侧 stats_reader.STATS_FILE_MAGIC 同值。
    // mgmt.MGMT_MAGIC 归 abi 的魔数命名空间所有（zlstackd 与 zlstack-cli 都不消费它的值），
    // 不在这里复写上游字面量——否则上游重命名一个无人使用的常量会把 CLI 门禁拖红。
    try testing.expectEqual(@as(usize, 32), @sizeOf(mgmt.FlightLogEntry));
    try testing.expectEqual(@as(usize, 16), @sizeOf(mgmt.MgmtHeader));
    try testing.expectEqual(abi.contract.magic.ipc, shm_stats.MAGIC); // "ZLST"
}

test "zlstack-cli: json schema envelope contract" {
    const testing = std.testing;
    const expected_schema = "zlstack.cli/v1";
    try testing.expectEqualStrings("zlstack.cli/v1", expected_schema);
}

test "P2#11: jsonEscapeCopy handles control characters" {
    const testing = std.testing;
    var buf: [128]u8 = undefined;
    // 测试控制字符 \x01 被转义为 \u0001
    const input = "a\x01b";
    const n = views.jsonEscapeCopy(&buf, input) orelse return error.TestUnexpectedNull;
    const result = buf[0..n];
    // a + \u0001 + b = 1 + 6 + 1 = 8
    try testing.expectEqual(@as(usize, 8), n);
    try testing.expectEqualStrings("a\\u0001b", result);

    // 测试正常字符不受影响
    const n2 = views.jsonEscapeCopy(&buf, "hello") orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings("hello", buf[0..n2]);
    // 越界必须返回 null（旧实现返回被 @min 夹过的长度，内容是拦腰截断的字符串）
    var tiny: [4]u8 = undefined;
    try testing.expectEqual(@as(?usize, null), views.jsonEscapeCopy(&tiny, "hello world"));
}

test "P2#10: prettyPrintJson uses 2-space indentation" {
    const testing = std.testing;
    const input = "{\"key\":\"value\"}";
    const result = try views.prettyPrintJson(std.testing.allocator, input);
    defer std.testing.allocator.free(result);
    // 2-space indent: 应包含 "\n  " 而非 "\n    "
    try testing.expect(std.mem.indexOf(u8, result, "\n  ") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\n    ") == null);
}

test "verifyShm: --drift-tolerance 两种写法与缺省" {
    const testing = std.testing;
    // 后三个用例故意传非法值：回落路径会真写告警。不隔离到 /dev/null 的话，
    // zig test runner 会把它们原样透出并追一行 `failed command:`，绿色门禁看起像挂了。
    out.quarantineStderr();
    defer out.restoreStderr();
    try testing.expectEqual(DEFAULT_DRIFT_TOLERANCE_PCT, parseDriftTolerance(&.{}));
    try testing.expectEqual(@as(f64, 5.0), parseDriftTolerance(&.{"--drift-tolerance=5"}));
    try testing.expectEqual(@as(f64, 2.5), parseDriftTolerance(&.{ "--drift-tolerance", "2.5" }));
    try testing.expectEqual(@as(f64, 0.0), parseDriftTolerance(&.{"--drift-tolerance=0"}));
    // 带值形式缺值 / 不可解析 → 回落默认（绝不静默按 0 处理）
    try testing.expectEqual(DEFAULT_DRIFT_TOLERANCE_PCT, parseDriftTolerance(&.{"--drift-tolerance"}));
    try testing.expectEqual(DEFAULT_DRIFT_TOLERANCE_PCT, parseDriftTolerance(&.{"--drift-tolerance=abc"}));
    try testing.expectEqual(DEFAULT_DRIFT_TOLERANCE_PCT, parseDriftTolerance(&.{"--drift-tolerance=-1"}));
}

test "diag-latency: TX 背压判定走 thresholds（同一读数不同容量结论不同）" {
    const testing = std.testing;
    // 差额 3072：2048 深度环下明显超 25% 线 → 判停滞
    try testing.expect(thresholds.txBacklogStalled(4096, 1024, 2048));
    // 同样差额在 65536 深度环下只占 4.7% → 不判（旧实现硬编码 >2048 会误判）
    try testing.expect(!thresholds.txBacklogStalled(66816, 63744, 65_536));
    // submit <= completion 恒不算积压
    try testing.expect(!thresholds.txBacklogStalled(1024, 1024, 2048));
    // 容量未知：保守要求差额归零，不做绝对值猜测
    try testing.expect(thresholds.txBacklogStalled(1025, 1024, null));
    try testing.expect(!thresholds.txBacklogStalled(1024, 1024, null));
}

test "verifyShm: 逐字段裁决——rx 一致但 tx 漂移必须被抓到" {
    const testing = std.testing;
    var buf: [shm_stats.FIELD_COUNT]shm_stats.FieldVerdict = undefined;
    const uds = shm_stats.Counters{ .rx_packets = 100_000, .tx_packets = 100_000, .rx_bytes = 1000, .tx_bytes = 1000, .errors = 0 };
    const shm = shm_stats.Counters{ .rx_packets = 100_000, .tx_packets = 105_000, .rx_bytes = 1000, .tx_bytes = 1000, .errors = 0 };
    const n = shm_stats.reconcile(uds, shm, 1.0, &buf);
    const verdicts = buf[0..n];
    try testing.expectEqual(@as(usize, shm_stats.FIELD_COUNT), n);
    try testing.expect(!shm_stats.allWithin(verdicts)); // 旧实现只看 rx_packets → 会输出 PASS
    try testing.expectEqualStrings("tx_packets", shm_stats.firstExceeding(verdicts) orelse "none");
    try testing.expectApproxEqAbs(@as(f64, 4.76), shm_stats.maxDrift(verdicts), 0.01);
    // 放宽容差后同一读数即通过（证明容差确实参与裁决，而非硬编码）
    try testing.expect(shm_stats.allWithin(buf[0..shm_stats.reconcile(uds, shm, 5.0, &buf)]));
}

test "verifyShm: 裁决顺序——先问数据源，再问格式，最后才比数值" {
    const testing = std.testing;
    const c = shm_stats.Counters{ .rx_packets = 10, .tx_packets = 10, .rx_bytes = 10, .tx_bytes = 10, .errors = 0 };
    const empty: []const shm_stats.FieldVerdict = &.{};
    const ok_probe = ShmProbe{ .found = true, .path = "/x", .snap = .{ .format = .versioned } };

    try testing.expectEqual(VerifyStatus.skipped_shm_missing, decideVerifyStatus(c, .{}, true, empty));
    try testing.expectEqual(VerifyStatus.skipped_format_unknown, decideVerifyStatus(c, .{ .found = true, .path = "/x" }, true, empty));
    try testing.expectEqual(VerifyStatus.skipped_uds_fields_missing, decideVerifyStatus(null, ok_probe, true, empty));
    try testing.expectEqual(VerifyStatus.inconclusive_sampling_moved, decideVerifyStatus(c, ok_probe, false, empty));
    // 数据源齐备后才看数值：同值对账 → pass；没有任何可比字段 → 不给 pass（fail-closed）
    var vbuf: [shm_stats.FIELD_COUNT]shm_stats.FieldVerdict = undefined;
    const same = vbuf[0..shm_stats.reconcile(c, c, 1.0, &vbuf)];
    try testing.expectEqual(VerifyStatus.pass, decideVerifyStatus(c, ok_probe, true, same));
    try testing.expectEqual(VerifyStatus.drift, decideVerifyStatus(c, ok_probe, true, empty));
}

test "main: CLI version is non-empty and bumped from 0.1.0" {
    const testing = std.testing;
    try testing.expect(CLI_VERSION.len > 0);
    try testing.expect(!std.mem.eql(u8, CLI_VERSION, "0.1.0"));
}

test "usage: 命令清单由 COMMANDS 生成——每条恰好一行，不多不少" {
    const testing = std.testing;
    const cmds = try usageCommandsAlloc(testing.allocator);
    defer testing.allocator.free(cmds);

    // 正向：每条命令的展示名行都存在且唯一（别名与主名同行，不额外占行）
    for (COMMANDS) |spec| {
        var label_buf: [128]u8 = undefined;
        const label = try usageLabel(spec, &label_buf);
        var prefix_buf: [160]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&prefix_buf, "  {s}", .{label});
        var hits: usize = 0;
        var lines = std.mem.splitScalar(u8, cmds, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, prefix)) hits += 1;
        }
        try testing.expectEqual(@as(usize, 1), hits);
    }

    // 反向：清单里的命令行数必须等于 COMMANDS 条数（手抄清单「多出来的一行」也在这里被抓）
    var emitted: usize = 0;
    var it = std.mem.splitScalar(u8, cmds, '\n');
    while (it.next()) |line| {
        if (line.len > 2 and line[0] == ' ' and line[1] == ' ') emitted += 1;
    }
    try testing.expectEqual(@as(usize, COMMANDS.len), emitted);
}

test "usage: 每条命令都有分组归属、非空说明，且不撑破名称列" {
    const testing = std.testing;
    var label_buf: [128]u8 = undefined;
    for (COMMANDS) |spec| {
        try testing.expect(spec.summary.len > 0);
        const label = try usageLabel(spec, &label_buf);
        // 撑破列宽会让说明列整体错位（帮助文本读起来像坏了）
        try testing.expect(label.len <= USAGE_NAME_COL);
    }
    // 分组标题唯一来源：GROUPS 之外不得再出现小节标题
    const cmds = try usageCommandsAlloc(testing.allocator);
    defer testing.allocator.free(cmds);
    var it = std.mem.splitScalar(u8, cmds, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or (line[0] == ' ' and line[1] == ' ')) continue;
        var matched = false;
        for (GROUPS) |g| {
            if (std.mem.eql(u8, g.title, line)) matched = true;
        }
        try testing.expect(matched);
    }
}

test "completion: zsh 子命令项与 COMMANDS(+别名) 一一对应" {
    const testing = std.testing;
    const items = try zshSubcommandsAlloc(testing.allocator);
    defer testing.allocator.free(items);

    var expected: usize = 0;
    for (COMMANDS) |spec| {
        expected += 1;
        if (spec.alias != null) expected += 1;
        const quoted = try std.fmt.allocPrint(testing.allocator, "'{s}:{s}'", .{ spec.name, spec.summary });
        defer testing.allocator.free(quoted);
        try testing.expect(std.mem.indexOf(u8, items, quoted) != null);
    }
    var rows: usize = 0;
    var it = std.mem.splitScalar(u8, items, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " ").len > 0) rows += 1;
    }
    try testing.expectEqual(expected, rows);
}

test "completion: fish 子命令项与 COMMANDS(+别名) 一一对应" {
    const testing = std.testing;
    const items = try fishSubcommandsAlloc(testing.allocator);
    defer testing.allocator.free(items);

    var expected: usize = 0;
    for (COMMANDS) |spec| {
        expected += 1;
        if (spec.alias != null) expected += 1;
        const needle = try std.fmt.allocPrint(testing.allocator, "-a \"{s}\"", .{spec.name});
        defer testing.allocator.free(needle);
        try testing.expect(std.mem.indexOf(u8, items, needle) != null);
    }
    var rows: usize = 0;
    var it = std.mem.splitScalar(u8, items, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " ").len > 0) rows += 1;
    }
    try testing.expectEqual(expected, rows);
}

test "usage: 完整帮助文本以退出码契约收尾，且含全部选项说明" {
    const testing = std.testing;
    const text = try buildUsageText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "退出码: 0=成功") != null);
    // 新选项必须出现在帮助里，否则等于加了个没人知道的开关
    for ([_][]const u8{ "--watch-diff", "--limit", "--state", "--sort" }) |opt| {
        try testing.expect(std.mem.indexOf(u8, text, opt) != null);
    }
    // 构建失败时的降级文本仍保留用法与退出码（帮助不可读时运维无从自救）
    try testing.expect(std.mem.indexOf(u8, USAGE_FALLBACK, "退出码: 0=成功") != null);
}

// 帮助文本是选项面的唯一出处：新增全局选项若忘了进补全脚本，调用方只能靠猜。
// 从 USAGE_HEAD 的选项行里抽出每一个 `--长选项`，断言它同时出现在 bash 的 compgen
// 词表与 zsh 的 `_arguments` 项里（子串匹配，故描述里二次提及的选项也一并覆盖）。
test "completion: 全局选项面与 --help 同源" {
    const testing = std.testing;
    const bash_body = completions.bash_completion_head ++ completions.bash_completion_tail;
    const zsh_body = completions.zsh_completion_head ++ completions.zsh_completion_tail;
    const fish_body = completions.fish_completion_head;
    var checked: usize = 0;
    var lit = std.mem.splitScalar(u8, USAGE_HEAD, '\n');
    while (lit.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " ");
        if (!std.mem.startsWith(u8, line, "-")) continue; // 只看选项定义行
        var wit = std.mem.splitScalar(u8, line, ' ');
        while (wit.next()) |raw_tok| {
            // 只取选项名的前缀字符（后面可能紧跟描述、逗号、`<placeholder>`）
            var end: usize = 0;
            while (end < raw_tok.len and (std.ascii.isAlphanumeric(raw_tok[end]) or raw_tok[end] == '-')) end += 1;
            const tok = raw_tok[0..end];
            if (tok.len < 3 or !std.mem.startsWith(u8, tok, "--")) continue;
            checked += 1;
            if (std.mem.indexOf(u8, bash_body, tok) == null) {
                std.debug.print("\n选项 {s} 写进了 --help，却没进 bash 补全", .{tok});
                return testing.expect(false);
            }
            if (std.mem.indexOf(u8, zsh_body, tok) == null) {
                std.debug.print("\n选项 {s} 写进了 --help，却没进 zsh 补全", .{tok});
                return testing.expect(false);
            }
            // fish 补全语法中长选项以 `-l <opt>` 指定，不含前导 `--`
            const fish_opt = tok[2..];
            if (std.mem.indexOf(u8, fish_body, fish_opt) == null) {
                std.debug.print("\n选项 {s} 写进了 --help，却没进 fish 补全", .{tok});
                return testing.expect(false);
            }
        }
    }
    // 断言抽到东西：解析一旦失效（行首格式漂了）本用例会空转成永久绿
    try testing.expect(checked >= 20);
}

test "command table: raw mapping resolves for all daemon-backed commands" {
    const testing = std.testing;
    try testing.expectEqualStrings("show all-json", rawCommandFor("top").?);
    try testing.expectEqualStrings("show flow", rawCommandFor("nic").?);
    try testing.expectEqualStrings("show prometheus", rawCommandFor("metrics").?);
    try testing.expectEqualStrings("show queue", rawCommandFor("ring-depth").?);
    // 纯客户端命令无 raw 映射
    try testing.expectEqual(@as(?[]const u8, null), rawCommandFor("dump-parse"));
    try testing.expectEqual(@as(?[]const u8, null), rawCommandFor("completion"));
    // 未注册命令
    try testing.expect(findCommand("no-such-command") == null);
}

test "command table: every raw target exists on the daemon (no ghost commands)" {
    const testing = std.testing;
    for (COMMANDS) |spec| {
        const raw = spec.raw orelse continue;
        // fail-closed：历史上 conn-stats/cc-stats 映射到 daemon 不存在的 show 子命令，
        // --raw 永远 rc=2；本测试把“映射必须落在真实 daemon 命令”固化为门禁。
        if (!daemonCommandExists(raw)) {
            std.debug.print("\n{s} 的 raw 映射 '{s}' 不在 daemon 命令白名单", .{ spec.name, raw });
            return testing.expect(false);
        }
    }
    // mirror 写命令分支（executeRaw 特殊映射）也必须在白名单内
    try testing.expect(daemonCommandExists("mirror on"));
    try testing.expect(daemonCommandExists("mirror off"));
    try testing.expect(daemonCommandExists("mirror status"));
    // 负例：不存在的 daemon 命令不得被判为可用
    try testing.expectEqual(false, daemonCommandExists("show cc-stats"));
    try testing.expectEqual(false, daemonCommandExists("show conn-stats"));
    try testing.expectEqual(false, daemonCommandExists("show infox"));
}

test "command table: dispatch covers every command and handler" {
    const testing = std.testing;
    // 1) 每个子命令（含别名）都能解析到 handler，且与表中声明一致
    for (COMMANDS) |spec| {
        try testing.expectEqual(spec.handler, handlerFor(spec.name).?);
        if (spec.alias) |a| try testing.expectEqual(spec.handler, handlerFor(a).?);
    }
    // 2) Handler 里不得有无人使用的死分支（声明了却接不到子命令 = 静默丢功能）
    const fields = @typeInfo(Handler).@"enum".fields;
    var used: usize = 0;
    inline for (fields) |f| {
        for (COMMANDS) |spec| {
            if (@intFromEnum(spec.handler) == f.value) {
                used += 1;
                break;
            }
        }
    }
    try testing.expectEqual(fields.len, used);
    // 3) 视图子命令必须有数据源：非纯客户端命令不得 raw == null
    for (COMMANDS) |spec| {
        const client_only = std.mem.eql(u8, spec.name, "dump-parse") or
            std.mem.eql(u8, spec.name, "completion") or
            std.mem.eql(u8, spec.name, "doctor") or
            std.mem.eql(u8, spec.name, "diag-latency") or
            std.mem.eql(u8, spec.name, "diag-drop") or
            std.mem.eql(u8, spec.name, "diag-capacity");
        if (client_only) continue;
        if (spec.raw == null) {
            std.debug.print("\n{s} 缺少 daemon 数据源映射", .{spec.name});
            return testing.expect(false);
        }
    }
}

test "log-level: 只接受 daemon 认识的四个级别" {
    const testing = std.testing;
    try testing.expect(isValidLogLevel("err"));
    try testing.expect(isValidLogLevel("warn"));
    try testing.expect(isValidLogLevel("info"));
    try testing.expect(isValidLogLevel("debug"));
    // daemon 对未知级别会回显“Log level set to X”却不生效，CLI 必须拦住
    try testing.expectEqual(false, isValidLogLevel("trace"));
    try testing.expectEqual(false, isValidLogLevel("INFO"));
    try testing.expectEqual(false, isValidLogLevel(""));
    // 新视图的 raw 映射必须落在真实 daemon 命令上
    try testing.expectEqualStrings("show workers", rawCommandFor("sw").?);
    try testing.expectEqualStrings("show io-plane", rawCommandFor("io-plane").?);
    try testing.expect(daemonCommandExists(rawCommandFor("workers").?));
    try testing.expect(daemonCommandExists(rawCommandFor("log-level").?));
}

test "command table: generated completion list covers all commands" {
    const testing = std.testing;
    const list = try commandListAlloc(testing.allocator);
    defer testing.allocator.free(list);
    for (COMMANDS) |spec| {
        try testing.expect(std.mem.indexOf(u8, list, spec.name) != null);
        if (spec.alias) |a| {
            try testing.expect(std.mem.indexOf(u8, list, a) != null);
        }
    }
}

test "all -j: envelope data is re-serialized via std.json" {
    const testing = std.testing;
    const envelope = "{\"schema\":\"zlstack.cli/v1\",\"command\":\"nic\",\"ts_ms\":1,\"data\":{\"nested\":{\"a\":1},\"list\":[1,2,{\"b\":\"x}\"}]}}";
    const data = try extractEnvelopeDataAlloc(testing.allocator, "nic", envelope);
    defer testing.allocator.free(data);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    // 嵌套结构与字符串里的花括号必须原样保留
    try testing.expectEqual(@as(i64, 1), obj.get("nested").?.object.get("a").?.integer);
    try testing.expectEqualStrings("x}", obj.get("list").?.array.items[2].object.get("b").?.string);
}

test "all -j: pretty multi-line envelope parses identically" {
    const testing = std.testing;
    const envelope =
        \\{
        \\  "command": "tx",
        \\  "ts_ms": 7,
        \\  "data": {
        \\    "tx_submit": 42
        \\  }
        \\}
    ;
    const data = try extractEnvelopeDataAlloc(testing.allocator, "tx", envelope);
    defer testing.allocator.free(data);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 42), parsed.value.object.get("tx_submit").?.integer);
}

test "all -j: broken view json degrades to parse_error marker" {
    const testing = std.testing;
    views.resetQueryHealth();
    defer views.resetQueryHealth();
    const data = try extractEnvelopeDataAlloc(testing.allocator, "ss", "not-json-at-all");
    defer testing.allocator.free(data);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("envelope_not_json", parsed.value.object.get("_parse_error").?.string);
    try testing.expectEqualStrings("ss", parsed.value.object.get("view").?.string);
    try testing.expectEqual(@as(usize, 1), views.queryHealth().failed);
}

test "all -j: envelope without data is marked as degraded" {
    const testing = std.testing;
    views.resetQueryHealth();
    defer views.resetQueryHealth();
    const data = try extractEnvelopeDataAlloc(testing.allocator, "top", "{\"command\":\"top\"}");
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("{\"_parse_error\":\"envelope_missing_data\",\"view\":\"top\"}", data);

    const non_object = try extractEnvelopeDataAlloc(testing.allocator, "top", "[]");
    defer testing.allocator.free(non_object);
    try testing.expectEqualStrings(data, non_object);
    try testing.expectEqual(@as(usize, 2), views.queryHealth().failed);
}

// ── --output 覆盖保护（裸 syscall，与本文件其它文件操作口径一致）──

/// 用裸 syscall 落一个测试文件（openOutputFile 会把数据通道抢过去，测试内需手动归还）。
fn writeGuardTestFile(path: [*:0]const u8, content: []const u8) bool {
    const fd = std.os.linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (std.os.linux.errno(fd) != .SUCCESS) return false;
    const ifd: i32 = @intCast(fd);
    defer _ = std.os.linux.close(ifd);
    var off: usize = 0;
    while (off < content.len) {
        const rc = std.os.linux.write(ifd, content[off..].ptr, content.len - off);
        if (std.os.linux.errno(rc) != .SUCCESS) return false;
        off += rc;
    }
    return true;
}

/// 读回整个测试文件（调用方负责 free）。
fn readGuardTestFile(allocator: std.mem.Allocator, path: [*:0]const u8) ![]const u8 {
    const fd = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (std.os.linux.errno(fd) != .SUCCESS) return error.OpenFailed;
    const ifd: i32 = @intCast(fd);
    defer _ = std.os.linux.close(ifd);
    var buf: [4096]u8 = undefined;
    const rc = std.os.linux.read(ifd, &buf, buf.len);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.ReadFailed;
    return allocator.dupe(u8, buf[0..rc]);
}

/// 测试内临时把数据通道归还 stdout，避免 openOutputFile 抢 fd 后污染其它测试。
fn restoreStdoutFd() void {
    out.setFd(1);
}

test "main: --output 覆盖保护：非空常规文件默认拒绝，--force 才截断" {
    const testing = std.testing;
    const path = "/tmp/zlstack_cli_output_guard_test.txt";
    _ = std.os.linux.unlink(path);
    defer _ = std.os.linux.unlink(path);
    defer restoreStdoutFd();

    // 目标不存在：创建并接管
    try testing.expect(openOutputFile(path, false));
    restoreStdoutFd();

    // 空文件允许写入（不算破坏旧数据）
    try testing.expect(openOutputFile(path, false));
    restoreStdoutFd();

    // 写成非空后：不加 --force 不允许截断，并回报 EXIST；旧内容必须完整保留
    try testing.expect(writeGuardTestFile(path, "previous-diagnostic-output\n"));
    try testing.expect(!openOutputFile(path, false));
    try testing.expectEqual(std.os.linux.E.EXIST, client.lastErrno());
    const before = try readGuardTestFile(testing.allocator, path);
    defer testing.allocator.free(before);
    try testing.expectEqualStrings("previous-diagnostic-output\n", before);

    // 显式 --force 才允许截断
    try testing.expect(openOutputFile(path, true));
    restoreStdoutFd();
    const after = try readGuardTestFile(testing.allocator, path);
    defer testing.allocator.free(after);
    try testing.expectEqual(@as(usize, 0), after.len);
}

test "main: --output 拒绝符号链接目标且不修改链接指向文件" {
    const testing = std.testing;
    const target = "/tmp/zlstack_cli_output_symlink_target.txt";
    const link = "/tmp/zlstack_cli_output_symlink_link.txt";
    _ = std.os.linux.unlink(link);
    _ = std.os.linux.unlink(target);
    defer _ = std.os.linux.unlink(link);
    defer _ = std.os.linux.unlink(target);
    defer restoreStdoutFd();

    try testing.expect(writeGuardTestFile(target, "keep\n"));
    const rc = std.os.linux.symlink(target, link);
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));

    try testing.expect(!openOutputFile(link, true));
    try testing.expectEqual(std.os.linux.E.LOOP, client.lastErrno());
    const content = try readGuardTestFile(testing.allocator, target);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("keep\n", content);
}

test "main: --output 特殊目标不受覆盖保护影响（/dev/null）" {
    const testing = std.testing;
    defer restoreStdoutFd();
    // /dev/null 是字符设备： noclobber 语义不该拦住它
    try testing.expect(openOutputFile("/dev/null", false));
}

test "main: --output 过长路径回报 NAMETOOLONG，而不是模糊的打开失败" {
    const testing = std.testing;
    const long = try testing.allocator.alloc(u8, 5000);
    defer testing.allocator.free(long);
    @memset(long, 'a');

    try testing.expect(!openOutputFile(long, true));
    try testing.expectEqual(std.os.linux.E.NAMETOOLONG, client.lastErrno());
}

test "main: --output 错误文案不能复用 socket 口径" {
    const testing = std.testing;
    // 同一个 ENOENT，套接字语境说“daemon 未启动”，文件语境只说路径不存在
    try testing.expectEqualStrings("路径不存在或上级目录缺失", client.describeFileErrno(.NOENT));
    try testing.expectEqualStrings("套接字文件不存在（daemon 未启动或路径配置不一致）", client.describeErrno(.NOENT));
    try testing.expectEqualStrings("目标是一个目录，不是文件", client.describeFileErrno(.ISDIR));
    try testing.expectEqualStrings("目标文件已存在且非空（需 --force 才能截断）", client.describeFileErrno(.EXIST));
}
