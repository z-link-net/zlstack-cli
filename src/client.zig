//! UDS 客户端通信与协议处理模块。
//!
//! 本模块只用 `std.os.linux.*` 原生 syscall。注意其返回值为 `usize`：
//! 错误以 `2^64 - |errno|` 编码，因此 **`rc < 0` 恒假**，必须先过
//! `std.os.linux.errno(rc)` 再决定是否把返回值当字节数（见 errnoOk 注释）。
const std = @import("std");

/// 默认 UDS 操作超时（毫秒）：连接/发送/接收共用。
pub const DEFAULT_TIMEOUT_MS: u32 = 3000;
/// 下限：低于此值的调试请求（如 --timeout 1）容易在慢 daemon 上误判不可达。
pub const MIN_TIMEOUT_MS: u32 = 100;
/// 上限：避免脚本因 daemon 卡死而永久挂起。
pub const MAX_TIMEOUT_MS: u32 = 300_000;

/// 响应体上限：超出即停读并显式标注截断（不再静默丢尾部）。
pub const MAX_RESP_CAP: usize = 4 * 1024 * 1024;
/// 单次 read 取块大小（栈上分配，消除每条命令的堆分配颠簸）。
const READ_CHUNK: usize = 32 * 1024;

/// 最近一次 UDS 操作失败的 errno（供 CLI 输出可诊断的错误，而不是统一成「不可达」）。
///
/// 连接侧状态统一收进 `Session`：此前是散落的文件级裸变量，没有「本次调用」边界——
/// 上一条命令的失败原因会一直挂在上面，`--watch` 里第 N 轮失败、第 N+1 轮成功仍可能
/// 被报成第 N 轮的 errno，结论无法归因；同时任何并行查询都会互相踩写。
pub const Session = struct {
    last_errno: std.os.linux.E = .SUCCESS,
    last_path: []const u8 = "",
    truncated: bool = false,
};

var session: Session = .{};

/// 清空连接侧状态：建连入口自动调用；测试用它消除用例之间的相互污染。
/// 注意不含 `configured_timeout_ms`——那是 `--timeout` 设定的一次性进程配置，不是调用态。
pub fn resetSession() void {
    session = .{};
}

pub fn lastErrno() std.os.linux.E {
    return session.last_errno;
}

pub fn setLastErrno(e: std.os.linux.E) void {
    session.last_errno = e;
}

/// errno 与出错路径必须成对记录：分开赋值时中途失败会留下「新 errno + 旧路径」，
/// 诊断信息因此指向一个根本没出错的候选。
pub fn setLastErrnoAt(e: std.os.linux.E, path: []const u8) void {
    session.last_errno = e;
    session.last_path = path;
}

/// 出错的套接字路径（多候选探测时保留最后一个）。
pub fn lastErrnoPath() []const u8 {
    return session.last_path;
}

/// 将 errno 翻译为可操作的诊断建议。
pub fn describeErrno(e: std.os.linux.E) []const u8 {
    return switch (e) {
        .SUCCESS => "无错误",
        .NOENT => "套接字文件不存在（daemon 未启动或路径配置不一致）",
        .ACCES => "权限不足（需 root 或加入对应用户组）",
        .CONNREFUSED => "连接被拒绝（socket 存在但无监听者：daemon 已退出或管理面未就绪）",
        .AGAIN => "资源暂时不可用 / 读写超时（SO_RCVTIMEO/SO_SNDTIMEO 到期）",
        .TIMEDOUT => "操作超时（daemon 未在超时内响应）",
        .PIPE, .CONNRESET => "连接被 daemon 重置",
        .NOTCONN => "套接字未连接",
        .NOTDIR => "路径中存在非目录组件",
        .ISDIR => "路径指向目录",
        .NAMETOOLONG => "套接字路径过长（sun_path 上限 108 字节，含结尾 NUL）",
        .MFILE, .NFILE => "文件描述符耗尽",
        .NOBUFS, .NOMEM => "内存/缓冲区不足",
        else => "未知 errno",
    };
}

/// 普通文件路径（--output 等）的 errno 文案：不能复用 socket 口径，
/// 否则“打开输出文件失败”会被误报成“daemon 未启动”。
pub fn describeFileErrno(e: std.os.linux.E) []const u8 {
    return switch (e) {
        .SUCCESS => "无错误",
        .NOENT => "路径不存在或上级目录缺失",
        .ACCES, .PERM => "权限不足（无法写入该路径）",
        .ISDIR => "目标是一个目录，不是文件",
        .NOTDIR => "路径中存在非目录组件",
        .NAMETOOLONG => "路径过长",
        .EXIST => "目标文件已存在且非空（需 --force 才能截断）",
        .MFILE, .NFILE => "文件描述符耗尽",
        .NOSPC => "磁盘空间不足",
        .ROFS => "文件系统只读",
        else => "未知 errno",
    };
}

/// 可配置的操作超时（毫秒），由 --timeout 设置；保留毫秒精度（旧实现整除为秒，
/// `--timeout 500` 会被放大成 1s）。
var configured_timeout_ms: u32 = DEFAULT_TIMEOUT_MS;

/// 响应是否因超过 `MAX_RESP_CAP` 被截断（每次 sendCommand 前重置）。
pub fn setConnectTimeout(timeout_ms: u32) void {
    configured_timeout_ms = @min(@max(timeout_ms, MIN_TIMEOUT_MS), MAX_TIMEOUT_MS);
}

/// 当前生效的超时（毫秒）。
pub fn timeoutMs() u32 {
    return configured_timeout_ms;
}

/// 最近一次 sendCommand 的响应是否被截断（视图据此标注数据不完整）。
pub fn lastResponseTruncated() bool {
    return session.truncated;
}

/// `std.os.linux` syscall 返回值的统一解包：成功返回原值，错误转 `E`。
/// 这是本文件唯一的 errno 判定入口，避免再出现 `rc < 0` 死分支（usize 返回值
/// 上恒假，会把 2^64-|errno| 当字节数累加，进而切片越界 panic）。
fn syscallErrno(rc: usize) std.os.linux.E {
    return std.os.linux.errno(rc);
}

/// 单调时钟毫秒数：测量耗时不受系统时间跳变/NTP 校正影响。
fn nowMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

/// 将 connect/socket 阶段的 errno 映射为可区分的 Zig error，供上层输出准确诊断。
fn errnoToError(e: std.os.linux.E) error{
    FileNotFound,
    AccessDenied,
    ConnectionRefused,
    ConnectionReset,
    NameTooLong,
    NotDir,
    IsDir,
    ProcessFdQuotaExceeded,
    SystemResources,
    Unexpected,
} {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.AccessDenied,
        .CONNREFUSED => error.ConnectionRefused,
        .PIPE, .CONNRESET => error.ConnectionReset,
        .NAMETOOLONG => error.NameTooLong,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .MFILE, .NFILE => error.ProcessFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

pub const Client = struct {
    sock_fd: i32,
    allocator: std.mem.Allocator,

    /// 严格模式：只连接给定路径，失败即报错。调用方显式指定 -s 时必须用此入口，
    /// 禁止静默回退到其他路径（连到错误实例会输出错误数据且无从察觉）。
    pub fn connect(allocator: std.mem.Allocator, path: []const u8) !Client {
        return connectAny(allocator, &.{path});
    }

    /// 按候选顺序尝试连接，全部失败时返回最后一个错误（候选选择策略由调用方决定）。
    /// errno → Zig error 的映射保留真实原因（ENOENT / EACCES / ECONNREFUSED 的运维含义不同）。
    pub fn connectAny(allocator: std.mem.Allocator, candidates: []const []const u8) !Client {
        // 建连即代表一次新的调用开始：先清空连接侧状态，下面的失败记录才只属于本次
        resetSession();
        var final_fd: ?i32 = null;
        var last_err: ?anyerror = null;

        for (candidates) |path| {
            if (path.len == 0) continue;
            var sockaddr: std.os.linux.sockaddr.un = .{
                .family = std.os.linux.AF.UNIX,
                .path = [_]u8{0} ** 108,
            };
            if (path.len >= sockaddr.path.len) {
                // 显式记录原因：否则调用方只能看到「不可达」，排障方向完全错
                setLastErrnoAt(.NAMETOOLONG, path);
                last_err = error.NameTooLong;
                continue;
            }
            @memcpy(sockaddr.path[0..path.len], path);

            const fd_rc = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0);
            const fd_e = syscallErrno(fd_rc);
            if (fd_e != .SUCCESS) {
                // fd_rc 在失败时是 2^64-|errno|，绝不可直接 @intCast 为 i32（会触发
                // integer cast overflow panic）；先判错再取 fd。
                setLastErrnoAt(fd_e, path);
                last_err = errnoToError(fd_e);
                continue;
            }
            const fd: i32 = @intCast(fd_rc);

            const conn_rc = std.os.linux.connect(fd, @ptrCast(&sockaddr), @sizeOf(std.os.linux.sockaddr.un));
            const conn_e = syscallErrno(conn_rc);
            if (conn_e == .SUCCESS) {
                // 毫秒精度超时：旧实现将 ms 整除为秒，--timeout 500 被放大为 1s
                const tv = std.os.linux.timeval{
                    .sec = @intCast(configured_timeout_ms / 1000),
                    .usec = @intCast(configured_timeout_ms % 1000 * 1000),
                };
                _ = std.os.linux.setsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(std.os.linux.timeval));
                _ = std.os.linux.setsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.SNDTIMEO, @ptrCast(&tv), @sizeOf(std.os.linux.timeval));
                final_fd = fd;
                break;
            } else {
                setLastErrnoAt(conn_e, path);
                _ = std.os.linux.close(fd);
                last_err = errnoToError(conn_e);
            }
        }

        if (final_fd) |fd| {
            return .{
                .sock_fd = fd,
                .allocator = allocator,
            };
        }
        return last_err orelse error.FileNotFound;
    }

    pub fn deinit(self: *Client) void {
        if (self.sock_fd >= 0) {
            _ = std.os.linux.close(self.sock_fd);
            self.sock_fd = -1;
        }
    }

    /// 发送文本命令并读取完整响应。
    ///
    /// 隐式契约：zlstackd 在响应完成后半关闭连接端（shutdown(SHUT_WR)），
    /// 因此 read 返回 0(EOF) 表示响应结束。
    ///
    /// 超时与失败语义（与退出码契约直接相关）：
    ///   - daemon 完全不应答 → `error.TimedOut`（SO_RCVTIMEO 到期且零字节）→ 上层降级为不可达；
    ///   - 已读到数据但未等到 EOF → 返回已读内容（不谎报完整），并记录截断/不足供视图标注；
    ///   - 响应超出 `MAX_RESP_CAP` → `lastResponseTruncated()` 置 true，调用方必须显式提示。
    pub fn sendCommand(self: *Client, cmd: []const u8) ![]u8 {
        session.truncated = false;

        // 命令长度不受固定缓冲限制（mirror 多参数/未来长命令会撑爆 [256]u8 并 panic）
        const msg = try std.fmt.allocPrint(self.allocator, "{s}\n", .{cmd});
        defer self.allocator.free(msg);
        try self.writeAll(msg);

        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(self.allocator);
        var chunk: [READ_CHUNK]u8 = undefined;

        const start_ms = nowMs();
        // 总体预算：单命令空闲超时由 SO_RCVTIMEO 保证，这里只防“无限持续渗数据”的死循环
        const overall_budget_ms: i64 = @min(@max(@as(i64, configured_timeout_ms) * 8, 10_000), MAX_TIMEOUT_MS);

        while (true) {
            if (buf.items.len >= MAX_RESP_CAP) {
                session.truncated = true;
                break; // 达到上限，停止读取并对外标注截断
            }
            if (nowMs() - start_ms > overall_budget_ms) {
                session.truncated = true;
                break;
            }
            const want = @min(chunk.len, MAX_RESP_CAP - buf.items.len);
            const rc = std.os.linux.read(self.sock_fd, &chunk, want);
            const e = syscallErrno(rc);
            if (e == .SUCCESS) {
                if (rc == 0) break; // EOF: zlstackd 半关闭连接，响应结束
                try buf.appendSlice(self.allocator, chunk[0..rc]);
                continue;
            }
            session.last_errno = e;
            if (e == .INTR) continue;
            if (e == .AGAIN) {
                // 旧实现在此处 `rc < 0` 恒假（read 返回 usize，EAGAIN 编码为 2^64-11），
                // 会把编码值当字节数累加→无符号回绕→切片越界 panic（rc=134）。
                if (buf.items.len == 0) return error.TimedOut;
                session.truncated = true;
                break; // 已有部分数据：按当前已读内容返回，并标注不完整
            }
            return error.ReadFailed;
        }

        return try buf.toOwnedSlice(self.allocator);
    }

    /// 写完整请求：全部 errno 判定走 `syscallErrno`，EAGAIN 用 poll 等待可写（不忙等）。
    fn writeAll(self: *Client, bytes: []const u8) !void {
        var sent: usize = 0;
        const start_ms = nowMs();
        while (sent < bytes.len) {
            const rc = std.os.linux.write(self.sock_fd, bytes[sent..].ptr, bytes.len - sent);
            const e = syscallErrno(rc);
            if (e == .SUCCESS) {
                if (rc == 0) return error.WriteFailed; // 零字节进帐：无进展，不得死循环
                sent += rc;
                continue;
            }
            session.last_errno = e;
            if (e == .INTR) continue;
            if (e == .AGAIN) {
                const elapsed = nowMs() - start_ms;
                if (elapsed > @as(i64, configured_timeout_ms)) return error.TimedOut;
                const remaining: i32 = @intCast(@max(@as(i64, 1), @as(i64, configured_timeout_ms) - elapsed));
                var pfd = [_]std.os.linux.pollfd{.{
                    .fd = self.sock_fd,
                    .events = std.os.linux.POLL.OUT,
                    .revents = 0,
                }};
                _ = std.os.linux.poll(&pfd, 1, remaining);
                continue;
            }
            if (e == .PIPE or e == .CONNRESET) return error.ConnectionReset;
            return error.WriteFailed;
        }
    }
};

test "client: timeout is milliseconds and clamped to usable range" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 3000), DEFAULT_TIMEOUT_MS);

    setConnectTimeout(500);
    try testing.expectEqual(@as(u32, 500), timeoutMs()); // 旧实现会整除成 1s

    setConnectTimeout(1); // 下限保护
    try testing.expectEqual(MIN_TIMEOUT_MS, timeoutMs());

    setConnectTimeout(999_999); // 上限保护，避免脚本永久挂起
    try testing.expectEqual(MAX_TIMEOUT_MS, timeoutMs());

    setConnectTimeout(DEFAULT_TIMEOUT_MS);
}

test "client: errno 解包不会把编码错误值当字节数" {
    const testing = std.testing;
    // EAGAIN(11) 在 usize 返回值上编码为 2^64-11：必须识别为错误，而不是 18446744073709551605
    const encoded: usize = @bitCast(@as(isize, -11));
    try testing.expectEqual(@as(usize, 18446744073709551605), encoded);
    try testing.expectEqual(std.os.linux.E.AGAIN, syscallErrno(encoded));
    // 正常字节数（如 5）必须仍判为成功，不能被当成错误
    try testing.expectEqual(std.os.linux.E.SUCCESS, syscallErrno(5));
    try testing.expectEqual(std.os.linux.E.SUCCESS, syscallErrno(0));
}

test "client: connect to nonexistent path reports FileNotFound" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const res = Client.connect(allocator, "/tmp/nonexistent_socket_test_path_12345.sock");
    try testing.expectError(error.FileNotFound, res);
    try testing.expectEqual(std.os.linux.E.NOENT, lastErrno());
}

test "client: Session 复位——上一轮失败不把 errno/路径泄漏到下一轮" {
    const testing = std.testing;
    setLastErrnoAt(.NOENT, "/tmp/stale.sock");
    try testing.expectEqualStrings("/tmp/stale.sock", lastErrnoPath());
    resetSession();
    try testing.expectEqual(std.os.linux.E.SUCCESS, lastErrno());
    try testing.expectEqualStrings("", lastErrnoPath());
    try testing.expect(!lastResponseTruncated());

    // 多候选探测：入口复位后仍保留「最后一个失败者」的归因
    const cands = [_][]const u8{ "/tmp/zlc-sess-a.sock", "/tmp/zlc-sess-b.sock" };
    if (Client.connectAny(testing.allocator, &cands)) |_| {
        return error.TestUnexpectedResult; // 不该连上
    } else |_| {}
    try testing.expectEqual(std.os.linux.E.NOENT, lastErrno());
    try testing.expectEqualStrings("/tmp/zlc-sess-b.sock", lastErrnoPath());
}

test "client: overlong socket path is rejected with NAMETOOLONG" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var long = [_]u8{'a'} ** 200;
    long[0] = '/';
    const res = Client.connect(allocator, &long);
    try testing.expectError(error.NameTooLong, res);
    try testing.expectEqual(std.os.linux.E.NAMETOOLONG, lastErrno());
}

/// 测试辅助：删除 unix socket 节点（不存在则忽略）。
fn unlinkOr(path: []const u8) void {
    var buf: [128:0]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    _ = std.os.linux.unlink(z.ptr);
}

test "client: silent daemon yields TimedOut, not a crash" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // 模拟“accept 但不回包、不关闭”的 daemon：这正是旧实现下 panic（rc=134）的场景
    const path = "/tmp/zlstack_cli_silent_test.sock";
    unlinkOr(path);

    var addr = [_]u8{0} ** 108;
    @memcpy(addr[0..path.len], path);
    const lfd_rc = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0);
    try testing.expectEqual(std.os.linux.E.SUCCESS, syscallErrno(lfd_rc));
    const lfd: i32 = @intCast(lfd_rc);
    errdefer _ = std.os.linux.close(lfd);

    var sa = std.os.linux.sockaddr.un{ .family = std.os.linux.AF.UNIX, .path = addr };
    const bind_rc = std.os.linux.bind(lfd, @ptrCast(&sa), @sizeOf(std.os.linux.sockaddr.un));
    try testing.expectEqual(std.os.linux.E.SUCCESS, syscallErrno(bind_rc));
    defer unlinkOr(path);
    try testing.expectEqual(std.os.linux.E.SUCCESS, syscallErrno(std.os.linux.listen(lfd, 4)));

    // 短超时：测试必须在亚秒级返回，而不是挂住或崩溃
    setConnectTimeout(MIN_TIMEOUT_MS);
    defer setConnectTimeout(DEFAULT_TIMEOUT_MS);

    var c = try Client.connect(allocator, path);
    defer c.deinit();
    const resp = c.sendCommand("show info");
    try testing.expectError(error.TimedOut, resp);
}
