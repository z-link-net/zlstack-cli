//! IO 平面装配状态透视。
//!
//! 数据源：daemon `show io-plane`（文本，首行表头 + 单行值）与 `show io-plane-json`（JSON 模式直通）。
//! 该视图回答的是「数据面到底装配起来没有」：queue 是否有物理 owner、flow/listener 路由是否建立、
//! failure_reason 是否非 none。历史缺陷是把这类「未装配」状态渲染成 0 值并通过（伪健康）。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

/// `show io-plane` 的单行状态。缺失字段保持默认值，由 `parsed` 标记是否真的解析成功。
pub const IoPlaneState = struct {
    parsed: bool = false,
    running: bool = false,
    queue_count: u64 = 0,
    runtime_count: u64 = 0,
    flow_route_count: u64 = 0,
    listener_route_count: u64 = 0,
    physical_owner: []const u8 = "",
    failure_reason: []const u8 = "",

    /// 物理 owner 是否已绑定（daemon 用字面 "none" 表示无 owner）。
    pub fn hasPhysicalOwner(self: IoPlaneState) bool {
        return self.parsed and self.physical_owner.len > 0 and
            !std.mem.eql(u8, self.physical_owner, "none");
    }

    /// 装配完整性问题位（纯函数，供单测覆盖生产阈值）：
    /// 未运行 / 无 owner / 无任何路由 / failure_reason 非 none 都是“未装配完成”，不得渲染为伪健康。
    pub const Issues = struct {
        not_running: bool = false,
        no_owner: bool = false,
        no_routes: bool = false,
        reported_failure: bool = false,

        pub fn count(self: Issues) usize {
            // @intFromBool 返回 u1，直接相加会溢出——先扩到 usize
            return @as(usize, @intFromBool(self.not_running)) +
                @intFromBool(self.no_owner) +
                @intFromBool(self.no_routes) +
                @intFromBool(self.reported_failure);
        }
    };

    pub fn checkAssembly(self: IoPlaneState) Issues {
        if (!self.parsed) return .{};
        return .{
            .not_running = !self.running,
            .no_owner = !self.hasPhysicalOwner(),
            .no_routes = self.flow_route_count == 0 and self.listener_route_count == 0,
            .reported_failure = self.failure_reason.len > 0 and !std.mem.eql(u8, self.failure_reason, "none"),
        };
    }
};

/// 解析 `show io-plane` 文本：跳过表头行，取首个 7 列数据行。
pub fn parseIoPlane(text: []const u8) IoPlaneState {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "RUNNING")) continue; // 表头
        var col = std.mem.tokenizeAny(u8, line, " \t");
        const running_tok = col.next() orelse continue;
        const queues = col.next() orelse continue;
        const runtimes = col.next() orelse continue;
        const flow_routes = col.next() orelse continue;
        const listener_routes = col.next() orelse continue;
        const owners = col.next() orelse continue;
        const reason = col.next() orelse continue;

        const running = std.mem.eql(u8, running_tok, "true");
        if (!running and !std.mem.eql(u8, running_tok, "false")) return .{}; // 列错位：不猜测
        return .{
            .parsed = true,
            .running = running,
            .queue_count = std.fmt.parseInt(u64, queues, 10) catch 0,
            .runtime_count = std.fmt.parseInt(u64, runtimes, 10) catch 0,
            .flow_route_count = std.fmt.parseInt(u64, flow_routes, 10) catch 0,
            .listener_route_count = std.fmt.parseInt(u64, listener_routes, 10) catch 0,
            .physical_owner = owners,
            .failure_reason = reason,
        };
    }
    return .{};
}

pub fn renderIoPlane(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    if (is_json) {
        // JSON 模式直接用 daemon 的结构化视图，避免客户端二次猜测字段含义
        // 直通也必须过 jsonOrMarker：旧版 daemon 不认 `show io-plane-json` 时回的是文本，
        // 拼进信封会让消费方拿到一整行非法 JSON，而不是一个可以定位的降级标记。
        if (queryUds(allocator, sock_path, "show io-plane-json")) |data| {
            defer allocator.free(data);
            printJsonEnvelope("io-plane", common.jsonOrMarker(data));
            return;
        }
        printJsonUnreachable("io-plane", sock_path);
        return;
    }

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[IO 平面装配状态] IO Plane Assembly{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    const resp_opt = queryUds(allocator, sock_path, "show io-plane");
    const resp = resp_opt orelse "";
    defer if (resp_opt) |s| allocator.free(s);

    if (resp_opt == null) {
        warnDaemonUnreachable("show io-plane", sock_path);
        return;
    }
    const st = parseIoPlane(resp);
    if (!st.parsed) {
        out.print("  {s}[?] 无法解析 `show io-plane` 响应（daemon 版本或列格式已变更），原始输出:{s}\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
        out.print("{s}\n\n", .{resp});
        return;
    }

    out.print("{s}[1. 装配计数]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  运行状态:   {s}{s}{s}\n", .{
        if (st.running) format.ansi(.green) else format.ansi(.red),
        if (st.running) "running" else "NOT running",
        format.ansi(.reset),
    });
    out.print("  队列数:     {s}{d}{s}   运行时数: {s}{d}{s}\n", .{
        format.ansi(.bold), st.queue_count,   format.ansi(.reset),
        format.ansi(.bold), st.runtime_count, format.ansi(.reset),
    });
    out.print("  flow 路由:  {s}{d}{s}   listener 路由: {s}{d}{s}\n", .{
        format.ansi(.bold), st.flow_route_count,     format.ansi(.reset),
        format.ansi(.bold), st.listener_route_count, format.ansi(.reset),
    });
    out.print("  物理 owner: {s}{s}{s}\n", .{
        if (st.hasPhysicalOwner()) format.ansi(.green) else format.ansi(.yellow),
        if (st.physical_owner.len > 0) st.physical_owner else "-",
        format.ansi(.reset),
    });
    out.print("  失败原因:   {s}{s}{s}\n\n", .{
        if (std.mem.eql(u8, st.failure_reason, "none")) format.ansi(.green) else format.ansi(.red),
        if (st.failure_reason.len > 0) st.failure_reason else "-",
        format.ansi(.reset),
    });

    out.print("{s}[2. 装配完整性]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    const issues = st.checkAssembly();
    if (issues.count() == 0) {
        out.print("  {s}[✓] IO 平面装配完整：owner 已绑定且路由非空{s}\n\n", .{ format.ansi(.green), format.ansi(.reset) });
        return;
    }
    if (issues.not_running) {
        out.print("  {s}[!] 协议栈未运行 (running=false){s}\n", .{ format.ansi(.yellow), format.ansi(.reset) });
    }
    if (issues.no_owner) {
        out.print("  {s}[!] 队列无物理 owner（XDP/AF_XDP 未绑定）{s}\n", .{ format.ansi(.yellow), format.ansi(.reset) });
    }
    if (issues.no_routes) {
        out.print("  {s}[!] flow 与 listener 路由均为空（尚未注册监听）{s}\n", .{ format.ansi(.yellow), format.ansi(.reset) });
    }
    if (issues.reported_failure) {
        out.print("  {s}[!] daemon 上报 failure_reason={s}{s}\n", .{ format.ansi(.red), st.failure_reason, format.ansi(.reset) });
    }
    out.print("  {s}提示: owner 为空通常是 zlwebserver 尚未通过 UDS 注册，或 redirect map 未写入目标端口。{s}\n\n", .{
        format.ansi(.dim), format.ansi(.reset),
    });
}

test "io_plane: parseIoPlane 跳过表头并按列解析" {
    const testing = std.testing;

    const st = parseIoPlane(
        \\RUNNING QUEUES RUNTIMES FLOW_ROUTES LISTENER_ROUTES PHYSICAL_OWNER FAILURE_REASON
        \\true 4 4 12 3 q0/owner1,q2/owner3 none
    );
    try testing.expectEqual(true, st.parsed);
    try testing.expectEqual(true, st.running);
    try testing.expectEqual(@as(u64, 4), st.queue_count);
    try testing.expectEqual(@as(u64, 12), st.flow_route_count);
    try testing.expectEqual(true, st.hasPhysicalOwner());

    // 仅有表头 / 空文本 → 未解析，不得当成「已装配但为 0」
    const none = parseIoPlane("RUNNING QUEUES RUNTIMES FLOW_ROUTES LISTENER_ROUTES PHYSICAL_OWNER FAILURE_REASON\n");
    try testing.expectEqual(false, none.parsed);
    const empty = parseIoPlane("");
    try testing.expectEqual(false, empty.parsed);
}

test "io_plane: 未装配状态必须产出问题项（不得伪健康）" {
    const testing = std.testing;

    const idle = IoPlaneState{
        .parsed = true,
        .running = false,
        .physical_owner = "none",
        .failure_reason = "none",
    };
    // not_running + no_owner + no_routes
    try testing.expectEqual(@as(usize, 3), idle.checkAssembly().count());

    const ok = IoPlaneState{
        .parsed = true,
        .running = true,
        .flow_route_count = 5,
        .physical_owner = "q0/owner1",
        .failure_reason = "none",
    };
    try testing.expectEqual(@as(usize, 0), ok.checkAssembly().count());

    const failed = IoPlaneState{
        .parsed = true,
        .running = true,
        .flow_route_count = 5,
        .physical_owner = "q0/owner1",
        .failure_reason = "app_registration_timeout",
    };
    const fl = failed.checkAssembly();
    try testing.expectEqual(@as(usize, 1), fl.count());
    try testing.expectEqual(true, fl.reported_failure);

    // 未解析时不产问题位：调用必须先按 !parsed 分支输出“无法解析”，不能落入“装配完整”
    const unparsed = (IoPlaneState{}).checkAssembly();
    try testing.expectEqual(@as(usize, 0), unparsed.count());
}
