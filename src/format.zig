//! 统一格式化与终端渲染工具。
//! 提供专业、美观的终端 ANSI 样式、指标单位换算、表格绘制与百分比进度条。

const std = @import("std");

/// 运行时颜色开关：false 时所有 Ansi 颜色码输出为空字符串。
/// 通过 `disableAnsiColors()` 在 --no-color 或非终端 stdout 时关闭。
var color_enabled: bool = true;

/// 禁用 ANSI 颜色码（--no-color 或 stdout 非 TTY 时调用）。
pub fn disableAnsiColors() void {
    color_enabled = false;
}

/// 自动检测：stdout 非 TTY 时禁用颜色。
pub fn autoDetectColor(fd: i32) void {
    const is_tty = std.c.isatty(fd) != 0;
    if (!is_tty) color_enabled = false;
}

/// 颜色模式（--color）：auto 遵循 TTY 与环境变量，always/never 强制。
pub const ColorMode = enum {
    auto,
    always,
    never,
};

fn envPresent(name: [*:0]const u8) bool {
    const v = std.c.getenv(name) orelse return false;
    return std.mem.len(v) > 0;
}

fn envEquals(name: [*:0]const u8, value: []const u8) bool {
    const v = std.c.getenv(name) orelse return false;
    return std.mem.eql(u8, std.mem.span(v), value);
}

/// 配置颜色输出。
/// auto：--output/管道 → 关闭；NO_COLOR → 关闭；CLICOLOR_FORCE≠0 → 打开；TERM=dumb → 关闭。
/// 探测对象是**数据输出 fd**（与渲染输出保持同一通道），避免探 stdout 而写 stderr 的错配。
pub fn configureColor(mode: ColorMode, output_is_tty: bool) void {
    color_enabled = switch (mode) {
        .always => true,
        .never => false,
        .auto => blk: {
            if (envPresent("NO_COLOR")) break :blk false;
            if (envPresent("CLICOLOR_FORCE") and !envEquals("CLICOLOR_FORCE", "0")) break :blk true;
            if (envEquals("TERM", "dumb")) break :blk false;
            break :blk output_is_tty;
        },
    };
}

/// P0#19: ANSI 颜色码通过运行时函数获取，确保 --no-color / 非 TTY 时动态返回空字符串。
/// 使用方式：将原来的 format.ansi(.red) 改为 ansi(.red)，ansi() 在运行时检查 color_enabled。
pub const AnsiCode = enum {
    reset,
    bold,
    dim,
    italic,
    underline,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    bg_black,
    bg_blue,
    bg_cyan,
    clear_screen,
};

/// 运行时获取 ANSI 码：颜色禁用时返回空字符串。
pub fn ansi(code: AnsiCode) []const u8 {
    if (!color_enabled) return "";
    return switch (code) {
        .reset => "\x1b[0m",
        .bold => "\x1b[1m",
        .dim => "\x1b[2m",
        .italic => "\x1b[3m",
        .underline => "\x1b[4m",
        .red => "\x1b[31m",
        .green => "\x1b[32m",
        .yellow => "\x1b[33m",
        .blue => "\x1b[34m",
        .magenta => "\x1b[35m",
        .cyan => "\x1b[36m",
        .white => "\x1b[37m",
        .bg_black => "\x1b[40m",
        .bg_blue => "\x1b[44m",
        .bg_cyan => "\x1b[46m",
        .clear_screen => "\x1b[2J\x1b[H",
    };
}

/// 进度条宽度常量（消除各视图中的魔术数字）
pub const BAR_WIDTH_WIDE: usize = 20; // 环水位/百分比条标准宽度
pub const BAR_WIDTH_NARROW: usize = 16; // SPSC 队列分布条紧凑宽度

// ============================================================================
// AF_XDP 环容量：唯一可信来源是 zlstackd `show queue` 下发的
// rx/tx/fill/comp_capacity（取自 daemon TOML af_xdp_*_entries）。
// CLI 不再内置任何假设容量：取不到容量时只显示占用槽位绝对值，
// 不渲染百分比/进度条（fail-closed，避免误导容量饱和判断）。
// ============================================================================

// 判定阈值不在本模块定义：唯一来源是 src/thresholds.zig（可经
// ZLSTACK_CLI_THRESHOLDS 覆盖）。历史上这里挂着 `RING_SATURATED_PCT = 50.0`，
// 名为「饱和」实为「提示」，与 diag 的 85% 饱和线互相矛盾，且 SPSC_DEPTH_WARN /
// TX_CQ_GAP_WARN 早已无人引用——format 只做纯格式化。

/// 格式化字节大小 (B, KiB, MiB, GiB)
pub fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    const f_bytes: f64 = @floatFromInt(bytes);
    if (bytes >= 1024 * 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.2} GiB", .{f_bytes / (1024.0 * 1024.0 * 1024.0)}) catch "N/A";
    } else if (bytes >= 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.2} MiB", .{f_bytes / (1024.0 * 1024.0)}) catch "N/A";
    } else if (bytes >= 1024) {
        return std.fmt.bufPrint(buf, "{d:.1} KiB", .{f_bytes / 1024.0}) catch "N/A";
    } else {
        return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "N/A";
    }
}

/// 格式化大计数值 (如 21,849 或 4.3M)
pub fn formatCount(buf: []u8, count: u64) []const u8 {
    const f_cnt: f64 = @floatFromInt(count);
    if (count >= 1_000_000_000) {
        return std.fmt.bufPrint(buf, "{d:.2}B", .{f_cnt / 1_000_000_000.0}) catch "N/A";
    } else if (count >= 1_000_000) {
        return std.fmt.bufPrint(buf, "{d:.2}M", .{f_cnt / 1_000_000.0}) catch "N/A";
    } else if (count >= 10_000) {
        return std.fmt.bufPrint(buf, "{d:.1}K", .{f_cnt / 1_000.0}) catch "N/A";
    } else {
        return std.fmt.bufPrint(buf, "{d}", .{count}) catch "N/A";
    }
}

/// 格式化微秒时延
/// P3#20: 处理负值和极大值边界
pub fn formatUs(buf: []u8, us: f64) []const u8 {
    // P3#20: 负值显示为 0
    if (us < 0.0) {
        return std.fmt.bufPrint(buf, "0.0 us", .{}) catch "N/A";
    }
    // P3#20: 极大值（≥1h = 3.6e9 us）转为小时格式
    if (us >= 3_600_000_000.0) {
        return std.fmt.bufPrint(buf, "{d:.2} h", .{us / 3_600_000_000.0}) catch "N/A";
    }
    if (us >= 1000.0) {
        return std.fmt.bufPrint(buf, "{d:.2} ms", .{us / 1000.0}) catch "N/A";
    } else {
        return std.fmt.bufPrint(buf, "{d:.1} us", .{us}) catch "N/A";
    }
}

/// P3#23: ASCII 模式开关，非 UTF-8 终端使用 ASCII 字符替代 Unicode 块字符。
var ascii_bar_mode: bool = false;

/// P3#23: 启用/禁用 ASCII 进度条模式
pub fn setAsciiBarMode(enabled: bool) void {
    ascii_bar_mode = enabled;
}

/// 生成水平 ASCII 进度条或水线槽位
pub fn renderBar(buf: []u8, percent: f64, width: usize) []const u8 {
    if (width < 4 or buf.len < width * 3 + 16) return "";
    const clamped_pct = @max(0.0, @min(100.0, percent));
    const fill_count: usize = @intFromFloat((clamped_pct / 100.0) * @as(f64, @floatFromInt(width)));

    var pos: usize = 0;
    buf[pos] = '[';
    pos += 1;

    // P3#23: ASCII 模式使用 # 和 -，UTF-8 模式使用 █ 和 ░
    if (ascii_bar_mode) {
        var i: usize = 0;
        while (i < width) : (i += 1) {
            buf[pos] = if (i < fill_count) '#' else '-';
            pos += 1;
        }
    } else {
        var i: usize = 0;
        while (i < width) : (i += 1) {
            if (i < fill_count) {
                @memcpy(buf[pos .. pos + 3], "█");
                pos += 3;
            } else {
                @memcpy(buf[pos .. pos + 3], "░");
                pos += 3;
            }
        }
    }

    buf[pos] = ']';
    pos += 1;

    const tail = std.fmt.bufPrint(buf[pos..], " {d:>5.1}%", .{clamped_pct}) catch "";
    return buf[0 .. pos + tail.len];
}

/// 在单行内定位键并提取值：要求 key 位于行首，且其后首个非空白字符为
/// '=' 或 ':'（值前的 '='/':'/空白 统一剥离）。严格键边界避免前缀误匹配
/// （如查 "rx_drop" 不会命中 "rx_drop_total=..."）。
fn findValInLine(raw_line: []const u8, key: []const u8) ?[]const u8 {
    // 先剥行首空白：daemon 侧任何「给 KV 行加缩进」的排版改动都会让严格行首判定整片落空，
    // 表现成「所有字段都是 0」而不是「读不到」——这是最难排查的一类假健康。
    const line = std.mem.trim(u8, raw_line, " \t");
    if (!std.mem.startsWith(u8, line, key)) return null;
    const after = std.mem.trim(u8, line[key.len..], " \t");
    if (after.len == 0 or (after[0] != '=' and after[0] != ':')) return null;
    return std.mem.trim(u8, after[1..], " \t");
}

/// 从 "k=v" 或 "k: v" 文本中查找整型值；字段缺失时返回 null（供 fail-closed 判定）。
pub fn parseKvIntOpt(text: []const u8, key: []const u8) ?u64 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        if (findValInLine(line, key)) |val_str| {
            // 取首个空白/NUL 之前的数字 token（兼容 "8"、"8 (units)" 等带尾注格式）
            var end: usize = 0;
            while (end < val_str.len and val_str[end] != ' ' and val_str[end] != '\t' and val_str[end] != 0) : (end += 1) {}
            // 值读不懂即 null：旧实现 `catch 0` 把 "n/a"/"—" 这类占位当成功读数 0，
            // 与 extractJson*Opt 修过的假健康同源（丢包列成 0 就是「零丢包」结论）
            return std.fmt.parseInt(u64, val_str[0..end], 10) catch null;
        }
    }
    return null;
}

/// 从形如 "k1=v1\nK2: v2" 的文本中查找整型值（缺失/不可解析时返回 0）
pub fn parseKvInt(text: []const u8, key: []const u8) u64 {
    return parseKvIntOpt(text, key) orelse 0;
}

/// 从形如 "k1=v1\nK2: v2" 的文本中查找字符串值。
pub fn parseKvString(text: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        if (findValInLine(line, key)) |v| return v;
    }
    return null;
}

test "format: formatBytes boundary" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0 B", formatBytes(&buf, 0));
    try std.testing.expectEqualStrings("1023 B", formatBytes(&buf, 1023));
    try std.testing.expectEqualStrings("1.0 KiB", formatBytes(&buf, 1024));
    try std.testing.expectEqualStrings("1.00 MiB", formatBytes(&buf, 1024 * 1024));
    try std.testing.expectEqualStrings("1.00 GiB", formatBytes(&buf, 1024 * 1024 * 1024));
}

test "format: formatCount boundary" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatCount(&buf, 0));
    try std.testing.expectEqualStrings("9999", formatCount(&buf, 9999));
    try std.testing.expectEqualStrings("10.0K", formatCount(&buf, 10000));
    try std.testing.expectEqualStrings("1.00M", formatCount(&buf, 1_000_000));
    try std.testing.expectEqualStrings("1.00B", formatCount(&buf, 1_000_000_000));
}

test "format: formatUs boundary" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0.0 us", formatUs(&buf, 0.0));
    try std.testing.expectEqualStrings("999.9 us", formatUs(&buf, 999.9));
    try std.testing.expectEqualStrings("1.00 ms", formatUs(&buf, 1000.0));
    try std.testing.expectEqualStrings("100.00 ms", formatUs(&buf, 100000.0));
    // P3#20: 负值显示为 0.0 us
    try std.testing.expectEqualStrings("0.0 us", formatUs(&buf, -1.0));
    try std.testing.expectEqualStrings("0.0 us", formatUs(&buf, -99999.0));
    // P3#20: 极大值转为小时格式
    try std.testing.expectEqualStrings("1.00 h", formatUs(&buf, 3_600_000_000.0));
    try std.testing.expectEqualStrings("2.50 h", formatUs(&buf, 9_000_000_000.0));
}

test "format: parseKvInt" {
    const text = "rx_packets=12345\ntx_bytes=67890\nerrors=0\n";
    try std.testing.expectEqual(@as(u64, 12345), parseKvInt(text, "rx_packets"));
    try std.testing.expectEqual(@as(u64, 67890), parseKvInt(text, "tx_bytes"));
    try std.testing.expectEqual(@as(u64, 0), parseKvInt(text, "errors"));
    try std.testing.expectEqual(@as(u64, 0), parseKvInt(text, "nonexistent"));
    try std.testing.expectEqual(@as(u64, 0), parseKvInt("", "anything"));
}

test "format: parseKv colon-separated daemon format" {
    // zlstackd `show info` 真实口径为 "Key: value"（mgmt_server.zig）
    const info = "Backend: af_xdp\nWorkers: 8\nShards: 4\nConns: 120\n";
    try std.testing.expectEqualStrings("af_xdp", parseKvString(info, "Backend").?);
    try std.testing.expectEqual(@as(u64, 8), parseKvInt(info, "Workers"));
    try std.testing.expectEqual(@as(u64, 4), parseKvInt(info, "Shards"));
    try std.testing.expect(parseKvIntOpt(info, "Nonexistent") == null);
    // 前缀不得误匹配
    const prefix = "rx_drop=1\nrx_drop_total=99\n";
    try std.testing.expectEqual(@as(u64, 1), parseKvInt(prefix, "rx_drop"));
    try std.testing.expectEqual(@as(u64, 99), parseKvInt(prefix, "rx_drop_total"));
    try std.testing.expect(parseKvInt(prefix, "rx_drop_x") == 0);
}

test "format: parseKv 容忍缩进且把不可解析值判为缺失" {
    const testing = std.testing;
    // daemon 排版加缩进后仍能取到值（旧实现整片落空 → 读 0）
    const indented = "  rx_packets=12345\n\terrors: 0\n";
    try testing.expectEqual(@as(?u64, 12345), parseKvIntOpt(indented, "rx_packets"));
    try testing.expectEqual(@as(?u64, 0), parseKvIntOpt(indented, "errors"));
    // 占位值不是读数：n/a / — 一律 null（旧实现返回 0，等于凭空造出一个健康零值）
    const placeholder = "drop_total=n/a\nrx_drop=—\n";
    try testing.expectEqual(@as(?u64, null), parseKvIntOpt(placeholder, "drop_total"));
    try testing.expectEqual(@as(?u64, null), parseKvIntOpt(placeholder, "rx_drop"));
    // 展示型兼容层仍按旧语义返回 0
    try testing.expectEqual(@as(u64, 0), parseKvInt(placeholder, "drop_total"));
}

test "format: parseKvString" {
    const text = "backend=af_xdp\nmode=zero_copy\n";
    try std.testing.expectEqualStrings("af_xdp", parseKvString(text, "backend").?);
    try std.testing.expectEqualStrings("zero_copy", parseKvString(text, "mode").?);
    try std.testing.expect(parseKvString(text, "nonexistent") == null);
}

test "format: renderBar" {
    var buf: [128]u8 = undefined;
    const bar0 = renderBar(&buf, 0.0, 10);
    try std.testing.expect(std.mem.indexOf(u8, bar0, "\xe2\x96\x91") != null); // ░
    try std.testing.expect(std.mem.indexOf(u8, bar0, "0.0%") != null);

    const bar100 = renderBar(&buf, 100.0, 10);
    try std.testing.expect(std.mem.indexOf(u8, bar100, "\xe2\x96\x88") != null); // █
    try std.testing.expect(std.mem.indexOf(u8, bar100, "100.0%") != null);

    // 越界值应 clamp
    const bar_neg = renderBar(&buf, -10.0, 10);
    try std.testing.expect(std.mem.indexOf(u8, bar_neg, "0.0%") != null);
    const bar_over = renderBar(&buf, 150.0, 10);
    try std.testing.expect(std.mem.indexOf(u8, bar_over, "100.0%") != null);

    // 缓冲过小返回空
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("", renderBar(&small, 50.0, 10));
}

test "format: ansi() color disable mechanism" {
    const testing = std.testing;
    // 默认颜色启用
    try testing.expect(color_enabled);
    try testing.expectEqualStrings("\x1b[31m", ansi(.red));

    // 禁用后 ansi() 返回空字符串
    disableAnsiColors();
    try testing.expect(!color_enabled);
    try testing.expectEqualStrings("", ansi(.red));
    try testing.expectEqualStrings("", ansi(.bold));
    try testing.expectEqualStrings("", ansi(.reset));

    // 恢复
    color_enabled = true;
    try testing.expectEqualStrings("\x1b[31m", ansi(.red));
    try testing.expectEqualStrings("\x1b[1m", ansi(.bold));
    try testing.expectEqualStrings("\x1b[0m", ansi(.reset));
}

test "P3#23: renderBar ASCII mode" {
    var buf: [128]u8 = undefined;
    // 默认 UTF-8 模式
    try std.testing.expect(!ascii_bar_mode);
    const bar_utf8 = renderBar(&buf, 50.0, 10);
    try std.testing.expect(std.mem.indexOf(u8, bar_utf8, "\xe2\x96\x88") != null); // █

    // 启用 ASCII 模式
    setAsciiBarMode(true);
    try std.testing.expect(ascii_bar_mode);
    const bar_ascii = renderBar(&buf, 50.0, 10);
    // ASCII 模式应包含 # 和 -，不包含 UTF-8 块字符
    try std.testing.expect(std.mem.indexOf(u8, bar_ascii, "#") != null);
    try std.testing.expect(std.mem.indexOf(u8, bar_ascii, "-") != null);
    try std.testing.expect(std.mem.indexOf(u8, bar_ascii, "\xe2\x96\x88") == null); // 不应包含 █
    try std.testing.expect(std.mem.indexOf(u8, bar_ascii, "\xe2\x96\x91") == null); // 不应包含 ░
    try std.testing.expect(std.mem.indexOf(u8, bar_ascii, "50.0%") != null);

    // 恢复
    setAsciiBarMode(false);
    try std.testing.expect(!ascii_bar_mode);
}
