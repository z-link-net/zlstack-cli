//! client 层的 UDS 契约（connect / connectAny / sendCommand / 失败语义）。
//!
//! 取代原 mock_daemon_test.zig：那份用裸 syscall 手写了第二个 daemon 替身，与
//! tests/uds_server.zig 完全重复，且断言只查「响应里有没有子串」——把整段响应换成
//! 别的文本它照样绿。这里改用统一替身，并把断言收紧成逐字节相等 + 候选回落 + 失败必有 errno。
const std = @import("std");
const client = @import("../client.zig");
const uds = @import("uds_server.zig");

const STATS_REPLY = "rx_packets=100\ntx_packets=200\nerrors=0\n";
const INFO_REPLY = "Version: 0.0.0-mock\n";

/// 替身线程 bind+listen 需要时间：一 spawn 就 connect 会随机 ECONNREFUSED/ENOENT，
/// 在 CI 上表现为无规律 flaky 红。用「重试到成功或额度用尽」把它变成确定性等待。
fn retryConnectAny(allocator: std.mem.Allocator, candidates: []const []const u8) !client.Client {
    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        if (client.Client.connectAny(allocator, candidates)) |c| return c else |err| {
            var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
            _ = std.os.linux.nanosleep(&ts, null);
            if (attempt == 59) return err;
        }
    }
    return error.ConnectionRefused;
}

fn connectWithRetry(allocator: std.mem.Allocator, path: []const u8) !client.Client {
    const one = [_][]const u8{path};
    return retryConnectAny(allocator, &one);
}

test "client: sendCommand 原样回连 daemon 响应（不裁剪、不重排）" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var path_buf: [128]u8 = undefined;
    const path = try uds.testSockPath(&path_buf, "client-echo");
    const replies = [_]uds.Reply{.{ .cmd = "show stats", .resp = STATS_REPLY }};

    // serveIdle：连接没来也会在空闲后退出，defer join 不会把测试挂死
    const t = try std.Thread.spawn(.{}, uds.serveIdle, .{ path, &replies, @as(usize, 1), @as(u32, 1500) });
    defer t.join();

    var c = try connectWithRetry(allocator, path);
    defer c.deinit();

    const resp = try c.sendCommand("show stats");
    defer allocator.free(resp);

    // 逐字节：视图按 key=value 解析，任何静默裁剪都会把统计值读成 0
    try testing.expectEqualStrings(STATS_REPLY, resp);
}

test "client: 未命中回放表的命令返回空响应，而不是别条命令的数据" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var path_buf: [128]u8 = undefined;
    const path = try uds.testSockPath(&path_buf, "client-miss");
    const replies = [_]uds.Reply{.{ .cmd = "show info", .resp = INFO_REPLY }};

    const t = try std.Thread.spawn(.{}, uds.serveIdle, .{ path, &replies, @as(usize, 1), @as(u32, 1500) });
    defer t.join();

    var c = try connectWithRetry(allocator, path);
    defer c.deinit();

    // 替身对未知命令不回数据 → 客户端读到 EOF 得到空切片。
    // 固化的语义是「空 ≠ 别的命令的内容」：视图层据此判定该数据源不可用（fail-closed）。
    const resp = try c.sendCommand("show nope");
    defer allocator.free(resp);
    try testing.expectEqual(@as(usize, 0), resp.len);
}

test "client: connectAny 按候选回落，首选路径不存在时必须连上第二个" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var path_buf: [128]u8 = undefined;
    const path = try uds.testSockPath(&path_buf, "client-fallback");
    const replies = [_]uds.Reply{.{ .cmd = "show info", .resp = INFO_REPLY }};

    const t = try std.Thread.spawn(.{}, uds.serveIdle, .{ path, &replies, @as(usize, 1), @as(u32, 1500) });
    defer t.join();

    // 默认候选探测依赖这个行为：一旦首选路径失败就报不可达，daemon 其实活着也看不见
    var candidates = [_][]const u8{ "/tmp/zlstack-cli-definitely-absent.sock", path };
    var c = try retryConnectAny(allocator, &candidates);
    defer c.deinit();

    const resp = try c.sendCommand("show info");
    defer allocator.free(resp);
    try testing.expectEqualStrings(INFO_REPLY, resp);
}

test "client: 套接字不存在时 connect 失败，且一定留下可诊断 errno" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var path_buf: [128]u8 = undefined;
    const path = try uds.testSockPath(&path_buf, "client-absent");

    if (client.Client.connect(allocator, path)) |c| {
        var opened = c;
        opened.deinit();
        return testing.expect(false); // 不该连上一个从未 bind 的套接字
    } else |_| {}

    // 只断言「有 errno」：ENOENT（文件不在）与 ECONNREFUSED（残留文件无人 listen）
    // 都属于「这条路径问不到」，具体区分交给 describeErrno 给运维看。
    try testing.expect(client.lastErrno() != .SUCCESS);
}
