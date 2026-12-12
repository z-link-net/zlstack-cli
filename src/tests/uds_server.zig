//! 测试用最小 daemon 替身。
//!
//! 只干一件事：按「命令前缀 → 固定响应」回放，让视图层能走完整数据路径
//! （connect → send → 读 EOF → 渲染），从而把渲染契约锁成 golden。
//! 全部走裸 syscall，与本仓库其它文件口径一致（不引入 std.fs/std.Io）。

const std = @import("std");

pub const Reply = struct {
    /// 命令前缀（daemon 侧 `show pipeline` 等），匹配到的第一条即回放。
    cmd: []const u8,
    /// 响应正文；客户端靠对端半关闭看到 EOF，因此结尾不需要额外标记。
    resp: []const u8,
};

/// 在 `path` 上回放 `replies`，服务满 `max_conns` 个连接后退出。
/// 任一环节失败直接返回（测试侧会因为读不到数据而失败，不做静默成功）。
pub fn serve(path: []const u8, replies: []const Reply, max_conns: usize) void {
    var pbuf: [128:0]u8 = undefined;
    const z = std.fmt.bufPrintZ(&pbuf, "{s}", .{path}) catch return;

    const lrc = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0);
    if (std.os.linux.errno(lrc) != .SUCCESS) return;
    const listen_fd: i32 = @intCast(lrc);
    defer _ = std.os.linux.close(listen_fd);

    var sa: std.os.linux.sockaddr.un = .{ .family = std.os.linux.AF.UNIX, .path = [_]u8{0} ** 108 };
    if (path.len >= sa.path.len) return;
    @memcpy(sa.path[0..path.len], path);
    _ = std.os.linux.unlink(z.ptr);
    const brc = std.os.linux.bind(listen_fd, @ptrCast(&sa), @sizeOf(std.os.linux.sockaddr.un));
    if (std.os.linux.errno(brc) != .SUCCESS) return;
    _ = std.os.linux.listen(listen_fd, 4);

    var served: usize = 0;
    while (served < max_conns) : (served += 1) {
        const arc = std.os.linux.accept(listen_fd, null, null);
        if (std.os.linux.errno(arc) != .SUCCESS) return;
        handleConn(@intCast(arc), replies);
    }
    _ = std.os.linux.unlink(z.ptr);
}

/// 测试用套接字路径（按 pid 区分，避免并行 CI 抢同一个文件）。
/// 返回带哨兵的切片：调用方要把它直接交给 unlink/bind 这类 `[*:0]const u8` 参数的裸 syscall。
pub fn testSockPath(buf: []u8, tag: []const u8) ![:0]const u8 {
    return try std.fmt.bufPrintZ(buf, "/tmp/zlstack-cli-{s}-{d}.sock", .{ tag, std.os.linux.getpid() });
}

/// 与 `serve` 相同的回放，但在 `idle_ms` 内没有新连接时退出。
/// 适用于“连多少次不确定”的冒烟测试：调用方不会因服务线程卡在 accept() 上而 join 不回来。
pub fn serveIdle(path: []const u8, replies: []const Reply, max_conns: usize, idle_ms: u32) void {
    var pbuf: [128:0]u8 = undefined;
    const z = std.fmt.bufPrintZ(&pbuf, "{s}", .{path}) catch return;

    const lrc = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0);
    if (std.os.linux.errno(lrc) != .SUCCESS) return;
    const listen_fd: i32 = @intCast(lrc);
    defer _ = std.os.linux.close(listen_fd);

    var sa: std.os.linux.sockaddr.un = .{ .family = std.os.linux.AF.UNIX, .path = [_]u8{0} ** 108 };
    if (path.len >= sa.path.len) return;
    @memcpy(sa.path[0..path.len], path);
    _ = std.os.linux.unlink(z.ptr);
    const brc = std.os.linux.bind(listen_fd, @ptrCast(&sa), @sizeOf(std.os.linux.sockaddr.un));
    if (std.os.linux.errno(brc) != .SUCCESS) return;
    _ = std.os.linux.listen(listen_fd, 64);

    var served: usize = 0;
    while (served < max_conns) : (served += 1) {
        var pfd = [1]std.os.linux.pollfd{.{ .fd = listen_fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
        const prc = std.os.linux.poll(&pfd, 1, @intCast(idle_ms));
        const pe = std.os.linux.errno(prc);
        if (pe == .INTR) continue;
        if (pe != .SUCCESS) break;
        if (pfd[0].revents == 0) break; // 空闲超时：没人再来了
        const arc = std.os.linux.accept(listen_fd, null, null);
        if (std.os.linux.errno(arc) != .SUCCESS) break;
        handleConn(@intCast(arc), replies);
    }
    _ = std.os.linux.unlink(z.ptr);
}

/// 与真实 daemon 一致的会话语义：**一条命令一个连接**，响应写完即半关闭，
/// 客户端靠读到 EOF 判定响应结束（见 client.zig 的 sendCommand）。
/// 因此一个连接只服务一条命令；多数据源视图要连多次，由 `max_conns` 控制服务几个连接。
fn handleConn(conn: i32, replies: []const Reply) void {
    var cbuf: [1024]u8 = undefined;
    var n: usize = 0;
    while (n < cbuf.len) {
        const rrc = std.os.linux.read(conn, cbuf[n..].ptr, cbuf.len - n);
        const e = std.os.linux.errno(rrc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) break;
        if (rrc == 0) break;
        n += rrc;
        if (std.mem.indexOfScalar(u8, cbuf[0..n], '\n') != null) break;
    }
    const req = std.mem.trimEnd(u8, cbuf[0..n], "\r\n");
    replyOnce(req, replies, conn);
    _ = std.os.linux.shutdown(conn, std.os.linux.SHUT.WR);
    _ = std.os.linux.close(conn);
}

/// 按前缀命中第一条就回放（与真实 daemon 的「一命令一应答」一致）。
fn replyOnce(req: []const u8, replies: []const Reply, conn: i32) void {
    for (replies) |r| {
        if (!std.mem.startsWith(u8, req, r.cmd)) continue;
        var off: usize = 0;
        while (off < r.resp.len) {
            const wrc = std.os.linux.write(conn, r.resp[off..].ptr, r.resp.len - off);
            if (std.os.linux.errno(wrc) != .SUCCESS) break;
            if (wrc == 0) break;
            off += wrc;
        }
        return;
    }
}

test "uds_server: 回放命令并可被半关闭读到 EOF" {
    const testing = std.testing;
    var sbuf: [64]u8 = undefined;
    const path = try testSockPath(&sbuf, "harness");
    const replies = [_]Reply{.{ .cmd = "show ping", .resp = "pong=1\n" }};

    const t = try std.Thread.spawn(.{}, serve, .{ path, &replies, @as(usize, 1) });
    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&ts, null);

    const cfd = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0);
    if (std.os.linux.errno(cfd) != .SUCCESS) {
        t.detach();
        _ = std.os.linux.unlink(path);
        return testing.expect(false);
    }
    const fd: i32 = @intCast(cfd);
    defer _ = std.os.linux.close(fd);

    var sa: std.os.linux.sockaddr.un = .{ .family = std.os.linux.AF.UNIX, .path = [_]u8{0} ** 108 };
    @memcpy(sa.path[0..path.len], path);
    const crc = std.os.linux.connect(fd, @ptrCast(&sa), @sizeOf(std.os.linux.sockaddr.un));
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(crc));

    const cmd = "show ping\n";
    _ = std.os.linux.write(fd, cmd.ptr, cmd.len);

    var rbuf: [64]u8 = undefined;
    var got: usize = 0;
    while (got < rbuf.len) {
        const rrc = std.os.linux.read(fd, rbuf[got..].ptr, rbuf.len - got);
        const e = std.os.linux.errno(rrc);
        if (e == .SUCCESS and rrc == 0) break; // EOF：半关闭生效
        if (e != .SUCCESS) break;
        got += rrc;
    }
    try testing.expectEqualStrings("pong=1\n", rbuf[0..got]);
    t.join();
}
