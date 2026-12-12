//! 渲染契约的逐行比对。
//!
//! golden 用 Zig 行字符串写在视图测试里，比对规则必须对"看不见的空白"免疫，
//! 否则编辑器/补丁流程吞掉行尾空格就会让门禁莫名变红：
//!   - 行尾的空格与制表符剔除（它们来自 `{s:<N}` 对齐填充，不是语义）
//!   - 两侧末尾的空白行剔除（结尾换行数不属于渲染语义契约）
//! 行内其余字符逐字符锁定：分节、标签、顺序、数值任一变动都会在此暴露。

const std = @import("std");

fn trimEol(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, " "), "\t");
}

/// 去掉末尾连续的空白行，返回不含结尾换行的文本。
pub fn stripBlankTail(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        const nl = std.mem.lastIndexOfScalar(u8, s[0..end], '\n') orelse break;
        if (trimEol(s[nl + 1 .. end]).len != 0) break;
        end = nl;
    }
    return s[0..end];
}

fn countLines(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 1;
    for (s) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

/// 逐行比对实际渲染文本与 golden；不匹配时打印出错行，避免只给"字符串不相等"。
/// `quiet` 供负向用例传 false：比对本就该失败时仍打一整屏 diff，会让绿色门禁输出
/// 一片红字——那会训练运维忽略真故障。quiet 路径不能用 `std.testing` 的断言：
/// `expectEqualStrings` / `expectEqual` 在返回 error 之前**自己就把 diff 写进了 stderr**，
/// 拦不住；因此这里改成手工比较后直接返回同一个错误码。
pub fn compare(got: []const u8, want: []const u8, quiet: bool) !void {
    const g = stripBlankTail(got);
    const w = stripBlankTail(want);

    const g_n = countLines(g);
    const w_n = countLines(w);
    if (w_n != g_n) {
        if (quiet) std.debug.print("golden 行数不符：期望 {d} 行，实际 {d} 行\n", .{ w_n, g_n });
        return error.TestExpectedEqual;
    }

    var it_g = std.mem.splitScalar(u8, g, '\n');
    var it_w = std.mem.splitScalar(u8, w, '\n');
    var idx: usize = 0;
    while (it_g.next()) |raw| : (idx += 1) {
        const want_line = it_w.next() orelse return error.TestExpectedEqual;
        const got_line = trimEol(raw);
        if (std.mem.eql(u8, want_line, got_line)) continue;
        if (quiet) std.debug.print(
            \\golden 第 {d} 行不匹配
            \\  expected: "{s}"
            \\  actual:   "{s}"
            \\
        , .{ idx, want_line, got_line });
        return error.TestExpectedEqual;
    }
}

test "golden: 行尾空格与结尾空白行不影响比对，行内差异必须暴露" {
    const testing = std.testing;

    // 行尾填充差异：必须视为相等
    try compare("  Load=1150       \n  Done\n\n\n", "  Load=1150\n  Done", true);
    // 行内填充差异：属于渲染契约，必须失败（负向用例不打印 diff，见 compare 的 quiet）
    try testing.expectError(error.TestExpectedEqual, compare("  Load=1150    x\n", "  Load=1150 y\n", false));
    // 多一行：必须失败（而不是被静默忽略）
    try testing.expectError(error.TestExpectedEqual, compare("a\nb\n", "a\n", false));
    // 空渲染：必须失败（视图没输出任何东西时不能算通过）
    try testing.expectError(error.TestExpectedEqual, compare("", "a\n", false));
    // 切片比对必须用 expectEqualStrings：expectEqual 对 slice 走的是指针相等
    try testing.expectEqualStrings("a", stripBlankTail("a\n\n  \n"));
}
