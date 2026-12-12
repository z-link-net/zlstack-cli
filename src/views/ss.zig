//! Socket 统计视图：show sockets/show listeners 结果展示。
const std = @import("std");
const os_paths = @import("../os_paths.zig");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");
const proc_scan = @import("proc_scan.zig");
const AppProcMap = proc_scan.AppProcMap;
const scanAppProcesses = proc_scan.scanAppProcesses;
const enrichSocketsText = proc_scan.enrichSocketsText;

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const queryUdsMulti = common.queryUdsMulti;
const printJsonEnvelope = common.printJsonEnvelope;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;
const jsonEscapeCopy = common.jsonEscapeCopy;

pub fn hasTableRows(table: []const u8) bool {
    const trimmed = std.mem.trim(u8, table, " \t\r\n");
    if (trimmed.len == 0) return false;
    const first_nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse return false;
    const rest = std.mem.trim(u8, trimmed[first_nl + 1 ..], " \t\r\n");
    return rest.len > 0;
}

/// `show listeners` 的一行（CSV）：ID,WORKER,PORT,ACTIVE,ZLINK_BOUND,BACKEND_BOUND,XSKMAP_READY,INGRESS_READY,LAST_ERROR
const ListenerRow = struct {
    id: u64,
    worker: u64,
    port: u64,
    active: bool,
    zlink_bound: bool,
    backend_bound: bool,
    xskmap_ready: bool,
    ingress_ready: bool,
    last_error: []const u8,
};

/// `show sockets` 的一行（空白分隔）：Netid State Recv-Q Send-Q Local Peer Tag
const SocketRow = struct {
    netid: []const u8,
    state: []const u8,
    recv_q: u64,
    send_q: u64,
    local: []const u8,
    peer: []const u8,
    tag: []const u8,
};

/// listeners 表解析结果。`dropped` = 看起来是数据行但不合列/数值契约的行数。
/// 静默丢弃会让「daemon 表结构漂移」表现为「监听端口变少」，运维据此排障就跑偏了。
const ListenerTable = struct { rows: []ListenerRow, dropped: usize };

/// sockets 表解析结果（字段口径同 ListenerTable）。
const SocketTable = struct { rows: []SocketRow, dropped: usize };

fn parseBoolToken(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "true") or std.mem.eql(u8, tok, "1");
}

/// 解析 listeners（跳过表头；兼容真实 daemon 空格分隔与 CSV 格式；列数/数值不合契约的行计入 dropped）。
fn parseListeners(allocator: std.mem.Allocator, text: []const u8) !ListenerTable {
    var rows = std.ArrayList(ListenerRow).empty;
    errdefer rows.deinit(allocator);
    var dropped: usize = 0;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    _ = lines.next(); // 表头
    while (lines.next()) |line| {
        var fields: [9][]const u8 = undefined;
        var n: usize = 0;
        const has_comma = std.mem.indexOfScalar(u8, line, ',') != null;
        if (has_comma) {
            var it = std.mem.splitScalar(u8, line, ',');
            while (it.next()) |f| {
                if (n == fields.len) break;
                fields[n] = f;
                n += 1;
            }
        } else {
            var it = std.mem.tokenizeAny(u8, line, " \t");
            while (it.next()) |f| {
                if (n == fields.len) break;
                fields[n] = f;
                n += 1;
            }
        }
        if (n < 9) {
            dropped += 1;
            continue;
        }
        // 三个数值列逐个解析并计入 dropped：原先 `catch continue` 一次性丢弃，丢多少行没人知道。
        const id = std.fmt.parseInt(u64, fields[0], 10) catch {
            dropped += 1;
            continue;
        };
        const worker = std.fmt.parseInt(u64, fields[1], 10) catch {
            dropped += 1;
            continue;
        };
        const port = std.fmt.parseInt(u64, fields[2], 10) catch {
            dropped += 1;
            continue;
        };
        try rows.append(allocator, .{
            .id = id,
            .worker = worker,
            .port = port,
            .active = parseBoolToken(fields[3]),
            .zlink_bound = parseBoolToken(fields[4]),
            .backend_bound = parseBoolToken(fields[5]),
            .xskmap_ready = parseBoolToken(fields[6]),
            .ingress_ready = parseBoolToken(fields[7]),
            .last_error = fields[8],
        });
    }
    return .{ .rows = try rows.toOwnedSlice(allocator), .dropped = dropped };
}

/// 解析 sockets 表（跳过表头；至少 7 列才视为有效行，不足者计入 dropped）。
fn parseSockets(allocator: std.mem.Allocator, text: []const u8) !SocketTable {
    var rows = std.ArrayList(SocketRow).empty;
    errdefer rows.deinit(allocator);
    var dropped: usize = 0;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    _ = lines.next(); // 表头
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        // 逐个字段判定：缺列的行以前被静默 continue，现在计入 dropped
        const netid = it.next() orelse {
            dropped += 1;
            continue;
        };
        const state = it.next() orelse {
            dropped += 1;
            continue;
        };
        const recv_q = it.next() orelse {
            dropped += 1;
            continue;
        };
        const send_q = it.next() orelse {
            dropped += 1;
            continue;
        };
        const local = it.next() orelse {
            dropped += 1;
            continue;
        };
        const peer = it.next() orelse {
            dropped += 1;
            continue;
        };
        const tag = it.next() orelse "-";
        try rows.append(allocator, .{
            .netid = netid,
            .state = state,
            .recv_q = std.fmt.parseInt(u64, recv_q, 10) catch 0,
            .send_q = std.fmt.parseInt(u64, send_q, 10) catch 0,
            .local = local,
            .peer = peer,
            .tag = tag,
        });
    }
    return .{ .rows = try rows.toOwnedSlice(allocator), .dropped = dropped };
}

// ── CLI 侧过滤（--limit / --state / --sort）───────────────────────────────

/// `--sort` 支持的键。`none` = 保持 daemon 原序。
pub const SortKey = enum { none, recvq, sendq, port, state };

/// ss 的过滤条件。daemon 不下推过滤，所以「取全量 → 本地筛」是唯一路径；
/// 但筛选必须可见：命中数与返回数分开输出，否则 `--limit 10` 会被读成总数 10。
pub const SsSelector = struct {
    /// 排序后只保留前 N 行
    limit: ?usize = null,
    /// 状态过滤（大小写不敏感；只作用于 sockets 的 State 列）
    state: ?[]const u8 = null,
    /// 排序键原文（"" = 原序）
    sort: []const u8 = "",

    pub fn isDefault(self: SsSelector) bool {
        return self.limit == null and self.state == null and self.sort.len == 0;
    }

    /// null = 非法排序键。笔误（`recv_q`）静默按原序返回的话，
    /// 运维会以为拿到的是「最重的连接」，实际是 daemon 顺序。
    pub fn sortKey(self: SsSelector) ?SortKey {
        if (self.sort.len == 0) return .none;
        if (std.mem.eql(u8, self.sort, "recvq")) return .recvq;
        if (std.mem.eql(u8, self.sort, "sendq")) return .sendq;
        if (std.mem.eql(u8, self.sort, "port")) return .port;
        if (std.mem.eql(u8, self.sort, "state")) return .state;
        return null;
    }

    /// 供错误提示回显的合法键列表（不再手抄第二份）。
    pub const SORT_KEY_NAMES = [_][]const u8{ "recvq", "sendq", "port", "state" };
};

pub const SsFilterError = error{UnknownSortKey};

/// 过滤 + 排序 + 截断的结果。`total` 是 daemon 原始行数，`matched` 是命中行数。
pub const Selection = struct {
    rows: []SocketRow,
    total: usize,
    matched: usize,
    truncated: bool,
};

/// 地址列尾部的端口号（`10.0.0.1:8080` / `*:8080` / `[::1]:9443`）；取不到返回 null。
fn portOf(addr: []const u8) ?u16 {
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return null;
    return std.fmt.parseInt(u16, addr[colon + 1 ..], 10) catch null;
}

fn stateRank(state: []const u8) u8 {
    // 按「离结束的远近」排：ESTAB 在前、监听次之、异常态靠后，便于只看活跃会话
    if (std.mem.eql(u8, state, "ESTAB")) return 0;
    if (std.mem.eql(u8, state, "LISTEN")) return 1;
    if (std.mem.eql(u8, state, "SYN_SENT") or std.mem.eql(u8, state, "SYN_RECV")) return 2;
    if (std.mem.eql(u8, state, "FIN_WAIT1") or std.mem.eql(u8, state, "FIN_WAIT2")) return 3;
    if (std.mem.eql(u8, state, "CLOSE_WAIT")) return 4;
    if (std.mem.eql(u8, state, "LAST_ACK")) return 5;
    if (std.mem.eql(u8, state, "TIME_WAIT")) return 6;
    return 7;
}

fn lessSocket(key: SortKey, a: SocketRow, b: SocketRow) bool {
    switch (key) {
        // 队列深度类：重的排前（要找积压）
        .recvq => return a.recv_q > b.recv_q,
        .sendq => return a.send_q > b.send_q,
        .port => {
            const ap = portOf(a.local) orelse return false;
            const bp = portOf(b.local) orelse return true;
            return ap < bp;
        },
        .state => return stateRank(a.state) < stateRank(b.state),
        .none => return false,
    }
}

fn lessListener(key: SortKey, a: ListenerRow, b: ListenerRow) bool {
    switch (key) {
        .port => return a.port < b.port,
        // listeners 没有队列/状态列：活跃端口排前，其余键退化为原序
        .state => return if (a.active != b.active) a.active else a.port < b.port,
        else => return false,
    }
}

/// 状态过滤：大小写不敏感（daemon 给 `ESTAB`，运维敲 `--state estab`）。
fn socketStateMatches(state: []const u8, want: ?[]const u8) bool {
    const w = want orelse return true;
    return std.ascii.eqlIgnoreCase(state, w);
}

/// sockets 行：就地过滤 + 排序 + 截断（rows 所有权仍属调用方）。
pub fn selectSockets(rows: []SocketRow, sel: SsSelector) !Selection {
    const total = rows.len;
    if (sel.sortKey() == null) return SsFilterError.UnknownSortKey;

    var n: usize = 0;
    for (rows) |r| {
        if (!socketStateMatches(r.state, sel.state)) continue;
        rows[n] = r;
        n += 1;
    }
    const matched = n;

    const key = sel.sortKey() orelse .none;
    if (key != .none) std.mem.sort(SocketRow, rows[0..n], key, lessSocket);

    const kept = if (sel.limit) |lim| @min(n, lim) else n;
    return .{ .rows = rows[0..kept], .total = total, .matched = matched, .truncated = kept < matched };
}

/// listeners 行：--state 不适用（CSV 无状态列），只排序与截断。
pub fn selectListeners(rows: []ListenerRow, sel: SsSelector) !Selection2 {
    const total = rows.len;
    if (sel.sortKey() == null) return SsFilterError.UnknownSortKey;

    const key = sel.sortKey() orelse .none;
    if (key != .none) std.mem.sort(ListenerRow, rows, key, lessListener);

    const kept = if (sel.limit) |lim| @min(total, lim) else total;
    return .{ .rows = rows[0..kept], .total = total, .matched = total, .truncated = kept < total };
}

pub const Selection2 = struct {
    rows: []ListenerRow,
    total: usize,
    matched: usize,
    truncated: bool,
};

/// 过滤条件的一行回显（文本与 JSON 共用同一措辞，避免两处描述漂移）。
pub fn selectorEchoInto(buf: []u8, sel: SsSelector) []const u8 {
    var pos: usize = 0;
    if (sel.state) |st| {
        const seg = std.fmt.bufPrint(buf[pos..], "state={s} ", .{st}) catch return buf[0..pos];
        pos += seg.len;
    }
    if (sel.sort.len > 0) {
        const seg = std.fmt.bufPrint(buf[pos..], "sort={s} ", .{sel.sort}) catch return buf[0..pos];
        pos += seg.len;
    }
    if (sel.limit) |lim| {
        const seg = std.fmt.bufPrint(buf[pos..], "limit={d} ", .{lim}) catch return buf[0..pos];
        pos += seg.len;
    }
    return buf[0..pos];
}

/// 把 daemon 文本表转成结构化 JSON（不再嵌 raw 字符串，便于 jq 直接过滤）。
/// 入参用 `?[]const u8`：数据源不可达与「表里就是没行」必须能被机读侧区分。
fn renderSsJson(allocator: std.mem.Allocator, listeners_opt: ?[]const u8, sockets_opt: ?[]const u8, sel: SsSelector) !void {
    const listeners = try parseListeners(allocator, listeners_opt orelse "");
    defer allocator.free(listeners.rows);
    const sockets = try parseSockets(allocator, sockets_opt orelse "");
    defer allocator.free(sockets.rows);

    // 默认选择子（无 --limit/--state/--sort）时 total == matched == returned，
    // 字段仍然全量下发：机读侧的 schema 不随命令行变化，否则 jq 表达式要分支写。
    const lsel = try selectListeners(listeners.rows, sel);
    const ssel = try selectSockets(sockets.rows, sel);

    var doc = std.ArrayList(u8).empty;
    defer doc.deinit(allocator);

    try doc.appendSlice(allocator, "{\"listeners\":[");
    for (lsel.rows, 0..) |l, idx| {
        if (idx != 0) try doc.append(allocator, ',');
        const head = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"worker\":{d},\"port\":{d},\"active\":{},\"zlink_bound\":{},\"backend_bound\":{},\"xskmap_ready\":{},\"ingress_ready\":{},\"last_error\":", .{ l.id, l.worker, l.port, l.active, l.zlink_bound, l.backend_bound, l.xskmap_ready, l.ingress_ready });
        defer allocator.free(head);
        try doc.appendSlice(allocator, head);
        try common.appendJsonStringValue(&doc, allocator, l.last_error);
        try doc.append(allocator, '}');
    }
    try doc.appendSlice(allocator, "],\"sockets\":[");
    for (ssel.rows, 0..) |s, idx| {
        if (idx != 0) try doc.append(allocator, ',');
        const head = try std.fmt.allocPrint(allocator, "{{\"netid\":\"{s}\",\"state\":\"{s}\",\"recv_q\":{d},\"send_q\":{d},\"local\":", .{ s.netid, s.state, s.recv_q, s.send_q });
        defer allocator.free(head);
        try doc.appendSlice(allocator, head);
        try common.appendJsonStringValue(&doc, allocator, s.local);
        try doc.appendSlice(allocator, ",\"peer\":");
        try common.appendJsonStringValue(&doc, allocator, s.peer);
        try doc.appendSlice(allocator, ",\"tag\":");
        try common.appendJsonStringValue(&doc, allocator, s.tag);
        try doc.append(allocator, '}');
    }
    // listener_count/socket_count 之外，把「坏行数」与「不可达源」一并下发：
    // 只有计数时，消费方无法区分「真的 0 个监听」与「表结构漂移 / daemon 没答」。
    var unavailable_buf: [64]u8 = undefined;
    const unavailable_json = common.unavailableJsonInto(
        &unavailable_buf,
        &.{ "listeners", "sockets" },
        &.{ listeners_opt != null, sockets_opt != null },
    );
    var echo_buf: [128]u8 = undefined;
    const selector_echo = selectorEchoInto(&echo_buf, sel);
    const tail = try std.fmt.allocPrint(allocator, "],\"listener_count\":{d},\"socket_count\":{d},\"listener_total\":{d},\"listener_matched\":{d},\"socket_total\":{d},\"socket_matched\":{d},\"listeners_truncated\":{},\"sockets_truncated\":{},\"selector\":\"{s}\",\"malformed_listener_rows\":{d},\"malformed_socket_rows\":{d},\"unavailable_sources\":[{s}]}}", .{
        lsel.rows.len,
        ssel.rows.len,
        lsel.total,
        lsel.matched,
        ssel.total,
        ssel.matched,
        lsel.truncated,
        ssel.truncated,
        selector_echo,
        listeners.dropped,
        sockets.dropped,
        unavailable_json,
    });
    defer allocator.free(tail);
    try doc.appendSlice(allocator, tail);

    printJsonEnvelope("ss", doc.items);
}

// ============================================================================
// 8. 用户态套接字与监听器 (ss)
// ============================================================================

pub fn renderSs(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool, sel: SsSelector) !void {
    const proc_map = scanAppProcesses();

    if (is_json) {
        const listeners_raw = queryUds(allocator, sock_path, "show listeners");
        defer if (listeners_raw) |s| allocator.free(s);
        const sockets_raw = queryUds(allocator, sock_path, "show sockets");
        defer if (sockets_raw) |s| allocator.free(s);
        const listeners_opt: ?[]const u8 = if (listeners_raw) |s| s else null;
        const sockets_enriched = if (sockets_raw) |raw|
            enrichSocketsText(allocator, raw, &proc_map) catch null
        else
            null;
        defer if (sockets_enriched) |s| allocator.free(s);
        const sockets_opt: ?[]const u8 = if (sockets_enriched) |s| s else (if (sockets_raw) |s| s else null);

        // fail-closed：两个主数据源均不可达时输出显式错误状态
        if (listeners_opt == null and sockets_opt == null) {
            printJsonUnreachable("ss", sock_path);
            return;
        }
        // zlstackd 的 show listeners/sockets 仅有文本表：CLI 侧解析为结构化数组，
        // 避免把整张表塞进 raw 字符串（下游无法 jq 过滤）。
        try renderSsJson(allocator, listeners_opt, sockets_opt, sel);
        return;
    }
    // P1-2: 批量查询 — 合并 listeners 和 sockets 两个查询
    const cmds = [_][]const u8{ "show listeners", "show sockets" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };
    const listeners_opt: ?[]const u8 = if (multi) |m| m[0] else null;
    const sockets_raw_opt: ?[]const u8 = if (multi) |m| m[1] else null;
    const sockets_enriched = if (sockets_raw_opt) |raw|
        enrichSocketsText(allocator, raw, &proc_map) catch null
    else
        null;
    defer if (sockets_enriched) |s| allocator.free(s);
    const sockets_opt: ?[]const u8 = if (sockets_enriched) |s| s else sockets_raw_opt;

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[用户态套接字与监听器表] Userspace Sockets & Connection Table{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (listeners_opt == null and sockets_opt == null) {
        warnDaemonUnreachable("ss 遥测 (show listeners / show sockets)", sock_path);
    }

    out.print("【1. 用户态监听端口 (Listeners)】\n", .{});
    if (listeners_opt == null) {
        // 旧实现在这里打印「当前暂无已注册监听端口」：把「问不到」说成「没有」，
        // 正好掩盖了最需要看见的 zlstackd 未注册 / 未启动。
        out.print("  {s}[✗] show listeners 数据源不可达（zlstackd 未响应或该命令无输出），监听端口状态未知{s}\n\n", .{ format.ansi(.red), format.ansi(.reset) });
    } else if (hasTableRows(listeners_opt.?)) {
        out.print("{s}\n", .{listeners_opt.?});
        if (parseListeners(allocator, listeners_opt.?)) |tbl| {
            defer allocator.free(tbl.rows);
            if (tbl.dropped > 0) out.print("  {s}[!] {d} 行不合 listeners CSV 契约（列数/数值解析失败）已被跳过：daemon 表结构可能已漂移{s}\n", .{ format.ansi(.yellow), tbl.dropped, format.ansi(.reset) });
        } else |_| {}
    } else {
        out.print("  (数据源可达但表为空：确已无监听端口，请确认 zlwebserver 已注册)\n\n", .{});
    }

    out.print("【2. 活跃 TCP 会话与连接状态 (Active Connections)】\n", .{});
    if (sockets_opt == null) {
        out.print("  {s}[✗] show sockets 数据源不可达（zlstackd 未响应或该命令无输出），连接状态未知{s}\n\n", .{ format.ansi(.red), format.ansi(.reset) });
    } else if (sel.isDefault()) {
        // 无过滤条件时原样输出 daemon 表（渲染契约不变，逐行 golden 仍然锁得住）
        out.print("{s}\n", .{sockets_opt.?});
        if (parseSockets(allocator, sockets_opt.?)) |tbl| {
            defer allocator.free(tbl.rows);
            if (tbl.dropped > 0) out.print("  {s}[!] {d} 行不合 sockets 契约（列数不足）已被跳过{s}\n", .{ format.ansi(.yellow), tbl.dropped, format.ansi(.reset) });
        } else |_| {}
    } else if (hasTableRows(sockets_opt.?)) {
        // 过滤模式：daemon 表原文含未命中行，不能再整片照打，改为自渲染命中行
        if (parseSockets(allocator, sockets_opt.?)) |tbl| {
            defer allocator.free(tbl.rows);
            renderFilteredSockets(tbl, sel) catch |err| {
                out.print("  {s}[!] 过滤渲染失败: {s}{s}\n", .{ format.ansi(.yellow), @errorName(err), format.ansi(.reset) });
            };
        } else |_| {
            out.print("  {s}[!] sockets 表不合契约，无法按 --state/--sort 过滤{s}\n", .{ format.ansi(.yellow), format.ansi(.reset) });
        }
    } else {
        out.print("  (数据源可达但无活跃 TCP 会话：连接数为 0 是真实观测结果)\n\n", .{});
    }
}

/// 过滤模式下的 sockets 表渲染：命中数与返回数分开显示（`--limit` 裁的是尾部）。
fn renderFilteredSockets(tbl: SocketTable, sel: SsSelector) !void {
    const ssel = try selectSockets(tbl.rows, sel);

    var echo_buf: [128]u8 = undefined;
    const echo = selectorEchoInto(&echo_buf, sel);
    out.print("  {s}[过滤] {s}命中 {d} / 原始 {d} 行，本次显示 {d} 行{s}\n", .{
        format.ansi(.dim), echo, ssel.matched, ssel.total, ssel.rows.len, format.ansi(.reset),
    });
    if (ssel.rows.len == 0) {
        out.print("  {s}[!] 过滤后无命中行（daemon 侧确实没有该状态的连接；不等于数据源失败）{s}\n\n", .{ format.ansi(.yellow), format.ansi(.reset) });
        return;
    }
    out.print("  {s}{s:<7}{s} {s}{s:<11}{s} {s}{s:>7}{s} {s}{s:>7}{s} {s}\n", .{
        format.ansi(.bold), "Netid",  format.ansi(.reset),
        format.ansi(.bold), "State",  format.ansi(.reset),
        format.ansi(.bold), "Recv-Q", format.ansi(.reset),
        format.ansi(.bold), "Send-Q", format.ansi(.reset),
        "Local Peer Tag",
    });
    for (ssel.rows) |r| {
        out.print("  {s:<7} {s:<11} {d:>7} {d:>7} {s}  {s}  {s}\n", .{ r.netid, r.state, r.recv_q, r.send_q, r.local, r.peer, r.tag });
    }
    if (ssel.truncated) out.print("  {s}[⚠ 输出截断] 命中 {d} 行，仅显示前 {d} 行（--limit 调整）{s}\n", .{
        format.ansi(.yellow), ssel.matched, ssel.rows.len, format.ansi(.reset),
    });
    if (tbl.dropped > 0) out.print("  {s}[!] {d} 行不合 sockets 契约（列数不足）已被跳过{s}\n", .{ format.ansi(.yellow), tbl.dropped, format.ansi(.reset) });
    out.print("\n", .{});
}

test "ss: json escaping of listeners and sockets" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;
    const raw_table = "tcp LISTEN 0 0 *:8080\n";
    const written = jsonEscapeCopy(&buf, raw_table) orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings("tcp LISTEN 0 0 *:8080\\n", buf[0..written]);
}

test "ss: parseListeners structured rows" {
    const testing = std.testing;
    const text =
        "ID,WORKER,PORT,ACTIVE,ZLINK_BOUND,BACKEND_BOUND,XSKMAP_READY,INGRESS_READY,LAST_ERROR\n" ++
        "1,0,8080,true,true,true,false,true,none\n" ++
        "2,1,8081,false,true,false,false,false,error.NotReady\n";
    const tbl = try parseListeners(testing.allocator, text);
    defer testing.allocator.free(tbl.rows);
    try testing.expectEqual(@as(usize, 2), tbl.rows.len);
    try testing.expectEqual(@as(usize, 0), tbl.dropped);
    try testing.expectEqual(@as(u64, 8080), tbl.rows[0].port);
    try testing.expect(tbl.rows[0].active);
    try testing.expect(!tbl.rows[0].xskmap_ready);
    try testing.expectEqualStrings("error.NotReady", tbl.rows[1].last_error);
}

test "ss: parseListeners counts malformed rows instead of dropping silently" {
    const testing = std.testing;
    const text =
        "ID,WORKER,PORT,ACTIVE,ZLINK_BOUND,BACKEND_BOUND,XSKMAP_READY,INGRESS_READY,LAST_ERROR\n" ++
        "1,0,8080,true,true,true,false,true,none\n" ++ // 正常
        "short,row\n" ++ // 列数不足
        "x,0,8081,true,true,true,true,true,none\n"; // 数值列非数字
    const tbl = try parseListeners(testing.allocator, text);
    defer testing.allocator.free(tbl.rows);
    try testing.expectEqual(@as(usize, 1), tbl.rows.len);
    try testing.expectEqual(@as(usize, 2), tbl.dropped);
}

test "ss: parseSockets structured rows" {
    const testing = std.testing;
    const text =
        "Netid  State      Recv-Q Send-Q Local Address:Port               Peer Address:Port                Tag\n" ++
        "tcp    LISTEN     0      0      10.0.0.1:8080              *:*                  web\n" ++
        "tcp    ESTAB      12     0      10.0.0.1:8080              10.0.0.2:54321       -\n";
    const tbl = try parseSockets(testing.allocator, text);
    defer testing.allocator.free(tbl.rows);
    try testing.expectEqual(@as(usize, 2), tbl.rows.len);
    try testing.expectEqual(@as(usize, 0), tbl.dropped);
    try testing.expectEqualStrings("LISTEN", tbl.rows[0].state);
    try testing.expectEqualStrings("10.0.0.1:8080", tbl.rows[0].local);
    try testing.expectEqualStrings("web", tbl.rows[0].tag);
    try testing.expectEqual(@as(u64, 12), tbl.rows[1].recv_q);
    try testing.expectEqualStrings("10.0.0.2:54321", tbl.rows[1].peer);
}

test "ss: parseSockets counts rows with missing columns" {
    const testing = std.testing;
    const text =
        "Netid  State  Recv-Q Send-Q Local Peer Tag\n" ++
        "tcp    LISTEN 0      0      10.0.0.1:8080 *:* web\n" ++
        "tcp    ESTAB\n"; // 列数不足
    const tbl = try parseSockets(testing.allocator, text);
    defer testing.allocator.free(tbl.rows);
    try testing.expectEqual(@as(usize, 1), tbl.rows.len);
    try testing.expectEqual(@as(usize, 1), tbl.dropped);
}

test "ss: --sort 解析与非法键" {
    const testing = std.testing;
    const dft = SsSelector{};
    const k_recvq = SsSelector{ .sort = "recvq" };
    const k_state = SsSelector{ .sort = "state" };
    const k_typo = SsSelector{ .sort = "recv_q" };
    try testing.expectEqual(@as(?SortKey, .none), dft.sortKey());
    try testing.expectEqual(@as(?SortKey, .recvq), k_recvq.sortKey());
    try testing.expectEqual(@as(?SortKey, .state), k_state.sortKey());
    // 笔误键必须是 null（main 据此退出码 4），不得退化成原序
    try testing.expectEqual(@as(?SortKey, null), k_typo.sortKey());

    var rows = [_]SocketRow{.{ .netid = "tcp", .state = "ESTAB", .recv_q = 1, .send_q = 0, .local = "10.0.0.1:8080", .peer = "*", .tag = "-" }};
    _ = &rows; // 就地过滤需要可写内存
    try testing.expectError(SsFilterError.UnknownSortKey, selectSockets(&rows, .{ .sort = "recv_q" }));
}

test "ss: --state 大小写不敏感，命中数与返回数分开" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const text =
        "Netid  State  Recv-Q Send-Q Local Peer Tag\n" ++
        "tcp    ESTAB      5      0      10.0.0.1:8080 10.0.0.2:1 -\n" ++
        "tcp    estab      90     0      10.0.0.1:8080 10.0.0.2:2 -\n" ++
        "tcp    CLOSE_WAIT 0      7      10.0.0.1:8080 10.0.0.2:3 -\n" ++
        "tcp    LISTEN     0      0      10.0.0.1:8443 *:* web\n";
    const tbl = try parseSockets(allocator, text);
    defer allocator.free(tbl.rows);

    // 小写查询命中大写行：total=4 / matched=2 / returned=1（limit 裁的是尾部）
    const sel = SsSelector{ .state = "estab", .sort = "recvq", .limit = 1 };
    const s = try selectSockets(tbl.rows, sel);
    try testing.expectEqual(@as(usize, 4), s.total);
    try testing.expectEqual(@as(usize, 2), s.matched);
    try testing.expectEqual(@as(usize, 1), s.rows.len);
    try testing.expect(s.truncated);
    // recvq 降序：积压最重的一条排第一
    try testing.expectEqual(@as(u64, 90), s.rows[0].recv_q);
}

test "ss: 默认选择子保持 daemon 原序与全量" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const text =
        "Netid  State  Recv-Q Send-Q Local Peer Tag\n" ++
        "tcp    ESTAB      5      0      10.0.0.1:8080 10.0.0.2:1 -\n" ++
        "tcp    ESTAB      90     0      10.0.0.1:8080 10.0.0.2:2 -\n";
    const tbl = try parseSockets(allocator, text);
    defer allocator.free(tbl.rows);
    const sel = SsSelector{};
    try testing.expect(sel.isDefault());
    const s = try selectSockets(tbl.rows, sel);
    try testing.expectEqual(@as(usize, 2), s.rows.len);
    try testing.expect(!s.truncated);
    try testing.expectEqual(@as(u64, 5), s.rows[0].recv_q); // 原序未被重排
}

test "ss: listeners 按端口排序、sockets 按端口解析" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const text =
        "ID,WORKER,PORT,ACTIVE,ZLINK_BOUND,BACKEND_BOUND,XSKMAP_READY,INGRESS_READY,LAST_ERROR\n" ++
        "1,0,8443,true,true,true,true,true,none\n" ++
        "2,1,80,false,true,false,false,false,none\n";
    const tbl = try parseListeners(allocator, text);
    defer allocator.free(tbl.rows);
    const s = try selectListeners(tbl.rows, .{ .sort = "port" });
    try testing.expectEqual(@as(u64, 80), s.rows[0].port);
    try testing.expectEqual(@as(u64, 8443), s.rows[1].port);
    try testing.expectEqual(@as(usize, 2), s.total);
}

test "ss: listeners 兼容真实 daemon 空格分隔格式" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const space_text =
        "ID WORKER PORT ACTIVE ZLINK_BOUND BACKEND_BOUND XSKMAP_READY INGRESS_READY LAST_ERROR\n" ++
        "1 0 8080 true true true true true -\n" ++
        "2 1 8081 false true true true true null\n";
    const tbl = try parseListeners(allocator, space_text);
    defer allocator.free(tbl.rows);
    try testing.expectEqual(@as(usize, 2), tbl.rows.len);
    try testing.expectEqual(@as(usize, 0), tbl.dropped);
    try testing.expectEqual(@as(u64, 8080), tbl.rows[0].port);
    try testing.expect(tbl.rows[0].active);
    try testing.expectEqualStrings("-", tbl.rows[0].last_error);
    try testing.expectEqual(@as(u64, 8081), tbl.rows[1].port);
    try testing.expect(!tbl.rows[1].active);
}

test "ss: 过滤条件回显不含秘密信息且可拼进 JSON" {
    const testing = std.testing;
    var buf: [128]u8 = undefined;
    const echo = selectorEchoInto(&buf, .{ .state = "ESTAB", .sort = "recvq", .limit = 10 });
    try testing.expectEqualStrings("state=ESTAB sort=recvq limit=10 ", echo);
    try testing.expectEqualStrings("", selectorEchoInto(&buf, .{}));
}

test "ss: hasTableRows detects table with and without data rows" {
    const testing = std.testing;
    try testing.expect(!hasTableRows(""));
    try testing.expect(!hasTableRows("   \n  \n"));
    try testing.expect(!hasTableRows("ID WORKER PORT ACTIVE\n"));
    try testing.expect(!hasTableRows("ID WORKER PORT ACTIVE\n\n"));
    try testing.expect(hasTableRows("ID WORKER PORT ACTIVE\n1 0 8080 true\n"));
}

test "ss: enrichSocketsText dynamically adds process name" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var map = AppProcMap{};
    const name = "zlwebserver";
    @memcpy(map.names[1][0..name.len], name);
    map.lens[1] = name.len;

    const raw =
        "Netid  State      Recv-Q Send-Q Local Address:Port               Peer Address:Port                Tag\n" ++
        "tcp    LISTEN     0      0      10.0.0.1:8080                    *:*                  app_1\n" ++
        "tcp    ESTAB      0      0      10.0.0.1:8080                    10.9.9.9:55555       app_2\n";

    const enriched = try enrichSocketsText(allocator, raw, &map);
    defer allocator.free(enriched);

    try testing.expect(std.mem.indexOf(u8, enriched, "app_1(zlwebserver)") != null);
    try testing.expect(std.mem.indexOf(u8, enriched, "app_2") != null);
}
