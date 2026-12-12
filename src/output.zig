//! zlstack-cli 统一输出通道。
//!
//! 输出契约（P0）：
//!   - 数据（表格/JSON/Prometheus 文本）→ fd 1（stdout），可被 --output 重定向到文件；
//!   - 诊断（错误/告警/进度提示）→ fd 2（stderr），不得污染管道与重定向文件。
//!
//! `capture` 模式用于把多个视图的 JSON 输出聚合成单个文档（all -j）。

const std = @import("std");
const os_paths = @import("os_paths.zig");
const swallowed = @import("swallowed.zig");

var out_fd: i32 = 1;
/// 诊断通道（stderr）fd：默认 2，只能由 `quarantineStderr()`（测试专用）临时改指。
var err_fd: i32 = 2;
var dev_null_fd: i32 = -1;
var bytes_written: u64 = 0;

/// 已写入数据通道的字节数（--output 结束时用于回报）。
pub fn bytesWritten() u64 {
    return bytes_written;
}

/// 捕获模式：非 null 时 print 写入内存而非 fd（用于 all -j 聚合）。
const Capture = struct {
    list: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,
    parent: ?*Capture,
    failed: bool = false,
};
var capture: ?*Capture = null;

/// 设置数据输出 fd（--output 时指向打开的文件）。
pub fn setFd(new_fd: i32) void {
    out_fd = new_fd;
}

/// 当前数据输出 fd（颜色自动探测以此为准）。
pub fn fd() i32 {
    return out_fd;
}

/// 数据输出通道是否为终端。
pub fn isTty() bool {
    return std.c.isatty(out_fd) != 0;
}

/// 诊断输出通道（stderr）是否为终端。
pub fn errIsTty() bool {
    return std.c.isatty(err_fd) != 0;
}

/// 当前诊断通道 fd（测试用它确认 quarantine/restore 真的接上了）。
pub fn errFd() i32 {
    return err_fd;
}

/// 直接指定诊断通道 fd（仅测试用：pipe 里读回才能证明 writeErr 真的走 err_fd，
/// 而不是又被人改回硬编码的 2）。生产只应经 quarantine/restore 这对可逆开关。
pub fn setErrFd(f: i32) void {
    err_fd = f;
}

/// 测试专用：把诊断输出指向 /dev/null。
/// 背景：负向用例（故意走不可达分支、故意传非法参数）会**真的**往 stderr 写告警，
/// 而 zig 的 test runner 会把子进程 stderr 原样透出并追打一行 `failed command:`，
/// 于是一条绿色门禁（169/169、RC=0）的日志里满屏看起像挂了——这会把运维训练成
/// 忽略真故障。生产路径不调用；打不开 /dev/null 时保持原样（诊断可见比日志干净重要）。
pub fn quarantineStderr() void {
    if (dev_null_fd < 0) {
        const path = os_paths.dev_null;
        const f = std.os.linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        dev_null_fd = switch (std.os.linux.errno(f)) {
            .SUCCESS => @intCast(f),
            else => return,
        };
    }
    err_fd = dev_null_fd;
}

/// 恢复诊断输出到真 stderr。与 quarantineStderr 成对使用。
pub fn restoreStderr() void {
    err_fd = 2;
}

/// EAGAIN 时最多等待对端可写的时间预算（背压不能变成忙等，也不能无限期卡住诊断输出）。
const WRITE_POLL_BUDGET_MS: u32 = 2_000;

/// 完整写入一个 fd。
/// 关键：`std.os.linux.write` 返回 usize，错误以 `2^64-|errno|` 编码，因此
/// `rc > 0` 对错误值恒为真（旧实现因此把 EPIPE/EBADF 当成“已写入天量字节”，静默丢数据）。
/// 必须先过 `errno()`：.SUCCESS 时 rc 才是已写字节数。
fn writeAllFd(f: i32, s: []const u8) void {
    var off: usize = 0;
    var waited_ms: u32 = 0;
    while (off < s.len) {
        const rc = std.os.linux.write(f, s[off..].ptr, s.len - off);
        const e = std.os.linux.errno(rc);
        if (e == .SUCCESS) {
            if (rc == 0) return; // 零字节推进：直接收尾，避免空转
            off += rc;
            continue;
        }
        // EINTR 可立即重试；EAGAIN/EPIPE 等下游背压或已关闭。
        if (e == .INTR) continue;
        if (e == .AGAIN) {
            // 管道/慢消费者对端：poll 等待可写（带预算），既不忙等也不无限期阻塞
            var pfd = [1]std.os.linux.pollfd{.{ .fd = f, .events = std.os.linux.POLL.OUT, .revents = 0 }};
            const prc = std.os.linux.poll(&pfd, 1, 100);
            const pe = std.os.linux.errno(prc);
            if (pe == .INTR) continue;
            if (pe != .SUCCESS) return;
            waited_ms += 100;
            if (waited_ms >= WRITE_POLL_BUDGET_MS) return;
            continue;
        }
        return; // EPIPE（下游关闭）/EBADF 等：终止写入，不当作 CLI 故障
    }
}

// ── --ascii 收口：在**唯一出口**做符号替换 ────────────────────────────────────────
// 视图层里的状态符号（→ ✓ ✗ ⚠ ━ ↓ │ ├ └ █ ░ Δ）是硬编码在 80 多个字符串字面量里的；
// 逐个改成条件表达式既易漏也不可维护。在这里换一次，对所有视图（含以后新增的）同时生效。
// 口径：只替换**绘制/状态符号**，中文标签不动——本选项承诺的是「不依赖宽字符/字体渲染
// 能力」，不是「整条流都是字节 ASCII」。
var ascii_mode: bool = false;

pub fn setAsciiMode(enabled: bool) void {
    ascii_mode = enabled;
}

pub fn isAsciiMode() bool {
    return ascii_mode;
}

/// 映射表：每条的 ascii 长度都 ≤ utf8 长度，因此转码后只会变短——
/// 按「输入块 ≤ 目标缓冲」分块就天然不会溢出（见 emitAscii 的分块条件）。
const ascii_map = [_]struct { utf8: []const u8, ascii: []const u8 }{
    .{ .utf8 = "→", .ascii = "->" },
    .{ .utf8 = "↓", .ascii = "v" },
    .{ .utf8 = "✓", .ascii = "OK" },
    .{ .utf8 = "✗", .ascii = "X" },
    .{ .utf8 = "⚠", .ascii = "!" },
    .{ .utf8 = "━", .ascii = "=" },
    .{ .utf8 = "│", .ascii = "|" },
    .{ .utf8 = "├", .ascii = "+" },
    .{ .utf8 = "└", .ascii = "`" },
    .{ .utf8 = "─", .ascii = "-" },
    .{ .utf8 = "█", .ascii = "#" },
    .{ .utf8 = "░", .ascii = "-" },
    .{ .utf8 = "Δ", .ascii = "D" },
};

/// 就地转码：未命中的多字节序列（中文标签）逐字节原样保留。
/// 循环步进全在分支里手写：`while (i < s.len) : (i += 1)` 会在命中映射后**再跳一格**，
/// 表现成“每个被替换的符号都多吞掉一个字节”。
fn transcodeAscii(dst: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            if (n >= dst.len) break;
            dst[n] = s[i];
            n += 1;
            i += 1;
            continue;
        }
        var mapped = false;
        for (ascii_map) |m| {
            if (std.mem.startsWith(u8, s[i..], m.utf8)) {
                if (n + m.ascii.len > dst.len) break;
                @memcpy(dst[n..][0..m.ascii.len], m.ascii);
                n += m.ascii.len;
                i += m.utf8.len;
                mapped = true;
                break;
            }
        }
        if (!mapped) {
            if (n >= dst.len) break;
            dst[n] = s[i];
            n += 1;
            i += 1; // 漏了 n += 1 就等于把整个未映射序列（中文标签）丢成空串
        }
    }
    return dst[0..n];
}

/// ASCII 模式下的写出：分块转码，且绝不把一个多字节序列劈在块边界上。
fn emitAscii(f: i32, s: []const u8) void {
    var rest = s;
    while (rest.len > 0) {
        var buf: [stack_buf_size]u8 = undefined;
        var take = @min(rest.len, buf.len);
        // 收尾若落在某个多字节序列内部，退回到序列边界（take==rest.len 是最后一块，无需退）
        while (take < rest.len and take > 0 and (rest[take] & 0xC0) == 0x80) : (take -= 1) {}
        const chunk = rest[0..take];
        rest = rest[take..];
        writeAllFd(f, transcodeAscii(&buf, chunk));
    }
}

/// 写入原始数据（不加换行）。
pub fn writeRaw(s: []const u8) void {
    if (capture) |active| {
        if (ascii_mode) {
            // 捕获模式（all -j）也要转码：否则同一选项下两条通道口径不一致。
            var buf: [stack_buf_size]u8 = undefined;
            active.list.appendSlice(active.allocator, transcodeAscii(&buf, s)) catch {
                active.failed = true;
                swallowed.note(.capture_append);
            };
            return;
        }
        active.list.appendSlice(active.allocator, s) catch {
            active.failed = true;
            swallowed.note(.capture_append);
        };
        return;
    }
    if (ascii_mode) {
        emitAscii(out_fd, s);
        bytes_written += s.len;
        return;
    }
    bytes_written += s.len;
    writeAllFd(out_fd, s);
}

/// 写入诊断信息到 stderr。
pub fn writeErr(s: []const u8) void {
    if (ascii_mode) {
        emitAscii(err_fd, s);
        return;
    }
    writeAllFd(err_fd, s);
}

const stack_buf_size = 4096;

/// 格式化输出到数据通道。
pub fn print(comptime fmt: []const u8, args: anytype) void {
    if (std.fmt.count(fmt, args) <= stack_buf_size) {
        var buf: [stack_buf_size]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        writeRaw(s);
        return;
    }
    // 超大输出（raw 文本 / 大 JSON）走堆分配，避免静默截断。
    const s = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
    defer std.heap.page_allocator.free(s);
    writeRaw(s);
}

/// 格式化输出到诊断通道（stderr）。
pub fn err(comptime fmt: []const u8, args: anytype) void {
    if (std.fmt.count(fmt, args) <= stack_buf_size) {
        var buf: [stack_buf_size]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        writeErr(s);
        return;
    }
    const s = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
    defer std.heap.page_allocator.free(s);
    writeErr(s);
}

/// 开始捕获数据输出；必须与 endCapture 配对。
pub fn beginCapture(allocator: std.mem.Allocator) !void {
    const next = try allocator.create(Capture);
    next.* = .{ .allocator = allocator, .parent = capture };
    capture = next;
}

/// 结束捕获并返回捕获内容（调用方负责 allocator.free）。
pub fn endCapture() ?[]const u8 {
    const active = capture orelse return null;
    capture = active.parent;
    const allocator = active.allocator;
    defer allocator.destroy(active);
    defer active.list.deinit(allocator);
    if (active.failed) return null;
    return active.list.toOwnedSlice(allocator) catch null;
}

/// 是否处于捕获模式。
pub fn isCapturing() bool {
    return capture != null;
}

test "output: --ascii 在出口收口状态符号，中文标签原样保留" {
    const testing = std.testing;
    setAsciiMode(true);
    defer setAsciiMode(false);

    try beginCapture(testing.allocator);
    print("健: ✓ ✗ ⚠ → ↓ │ ├ └ ━ ─ █ ░ Δ\n", .{});
    const captured = endCapture();
    try testing.expect(captured != null);
    defer testing.allocator.free(captured.?);
    // 状态/绘制符号全部变成 ASCII 近似；中文标签一个字节不动。
    const want = "健: OK X ! -> v | + ` = - # - D\n";
    try testing.expectEqualStrings(want, captured.?);
    // 转码后的字节流不得含任何映射过的符号
    for (ascii_map) |m| {
        try testing.expect(std.mem.indexOf(u8, captured.?, m.utf8) == null);
    }
}

test "output: --ascii 分块不劈开多字节序列" {
    const testing = std.testing;

    // 超块输出只能走 emitAscii（它按 stack_buf_size 分块写 fd），因此本用例用 pipe：
    // 捕获模式是整块转码，走不到分块分支。
    var fds: [2]i32 = undefined;
    if (std.os.linux.pipe2(&fds, .{}) != 0) return; // 环境不支持：不强制失败
    defer _ = std.os.linux.close(fds[0]);

    setAsciiMode(true);
    defer setAsciiMode(false);
    const saved_fd = fd();
    setFd(fds[1]);

    // 中文（每字 3 字节）× 3000：块边界必然落在序列内部，旧写法会输出残缺字节。
    const big = "中" ** 3000;
    writeRaw(big);
    setFd(saved_fd);
    // 先关写端，读端才能读到 EOF；不关则下面 read 永久阻塞（本用例曾因此挂住整个 test 步）。
    _ = std.os.linux.close(fds[1]);

    var total: usize = 0;
    var rbuf: [8192]u8 = undefined;
    const seq = [_]u8{ 0xE4, 0xB8, 0xAD }; // 「中」的 UTF-8 字节序
    while (total < 9000) {
        const rrc = std.os.linux.read(fds[0], &rbuf, rbuf.len);
        if (std.os.linux.errno(rrc) != .SUCCESS or rrc <= 0) break;
        for (rbuf[0..rrc]) |b| {
            // 逐字节校验：偏移必须是 E4 B8 AD 循环，否则说明块边界剖开了序列
            try testing.expectEqual(seq[total % 3], b);
            total += 1;
        }
    }
    try testing.expectEqual(@as(usize, 9000), total);
}

test "output: capture collects data without touching fd" {
    const testing = std.testing;
    // 隔离 stderr：测试里任何一条往 stderr 的写入，都会让 zig build runner 在**绿色**
    // 门禁上打出一块 `+- run test w` / `failed command:` 的失败样式输出（已实测）。
    // 本用例的断言（captured 只有 "hello world"）已经证明了 err 不进捕获，内容无需真打印。
    quarantineStderr();
    defer restoreStderr();
    try beginCapture(testing.allocator);
    print("hello {s}\n", .{"world"});
    err("这条不该出现在捕获里\n", .{});
    const captured = endCapture();
    try testing.expect(captured != null);
    defer testing.allocator.free(captured.?);
    try testing.expectEqualStrings("hello world\n", captured.?);
    try testing.expect(!isCapturing());
}

test "output: writeAllFd 按 errno 判定，不错把错误码当字节数" {
    const testing = std.testing;

    // 真实管道：写入成功且内容可读回
    var fds: [2]i32 = undefined;
    if (std.os.linux.pipe2(&fds, .{}) != 0) return; // 环境不支持：不强制失败
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }

    const msg = "zlstack-output-contract\n";
    writeAllFd(fds[1], msg);
    var rbuf: [64]u8 = undefined;
    const rrc = std.os.linux.read(fds[0], &rbuf, rbuf.len);
    if (std.os.linux.errno(rrc) != .SUCCESS) {
        std.debug.print("writeAllFd 后读回失败（errno={any}）\n", .{std.os.linux.errno(rrc)});
        return testing.expect(false);
    }
    try testing.expectEqualStrings(msg, rbuf[0..rrc]);

    // 已关闭的 fd：errno=EBADF 必须终止写入且不死循环（旧实现会把 2^64-9 当字节数累加）
    var closed: [2]i32 = undefined;
    if (std.os.linux.pipe2(&closed, .{}) != 0) return;
    _ = std.os.linux.close(closed[1]);
    writeAllFd(closed[1], msg); // 返回即正确；挂死会在 timeout 下表现
}

test "output: large output exceeds stack buffer without truncation" {
    const testing = std.testing;
    try beginCapture(testing.allocator);
    const big = "x" ** 9000;
    print("{s}", .{big});
    const captured = endCapture();
    try testing.expect(captured != null);
    defer testing.allocator.free(captured.?);
    try testing.expectEqual(@as(usize, 9000), captured.?.len);
}

test "output: 诊断输出走 err_fd（隔离/恢复可逆）" {
    const testing = std.testing;
    var fds: [2]i32 = undefined;
    if (std.os.linux.pipe2(&fds, .{}) != 0) return;
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }

    const before = errFd();
    setErrFd(fds[1]);
    err("diag={d}\n", .{7});
    setErrFd(before);

    var rb: [32]u8 = undefined;
    const rrc = std.os.linux.read(fds[0], &rb, rb.len);
    if (std.os.linux.errno(rrc) != .SUCCESS) return testing.expect(false);
    // 读得到 = writeErr 真的按 err_fd 落盘；读不到则说明有人把它改回了硬编码 2
    try testing.expectEqualStrings("diag=7\n", rb[0..rrc]);

    quarantineStderr();
    try testing.expect(errFd() != 2); // 打不开 /dev/null 时会保持原样（不默默弄丢诊断）
    err("这条应进 /dev/null\n", .{});
    restoreStderr();
    try testing.expectEqual(@as(i32, 2), errFd());
}

test "output: nested capture restores its parent" {
    const allocator = std.testing.allocator;
    try beginCapture(allocator);
    defer if (endCapture()) |captured| allocator.free(captured);
    writeRaw("before ");
    try beginCapture(allocator);
    writeRaw("child");
    const child = endCapture() orelse return error.CaptureFailed;
    defer allocator.free(child);
    writeRaw("after");
    const outer = endCapture() orelse return error.CaptureFailed;
    defer allocator.free(outer);
    try std.testing.expectEqualStrings("child", child);
    try std.testing.expectEqualStrings("before after", outer);
}
