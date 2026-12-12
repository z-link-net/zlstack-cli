//! 崩溃黑匣子 FlightLog 二进制转储解析器。
//!
//! 逐条解码 32 字节定长的 FlightLogEntry，提供时间线追踪、事件过滤与结构化 JSON 导出。

const std = @import("std");
const out = @import("output.zig");
const format = @import("format.zig");
const abi = @import("zlstack_abi");
const mgmt = abi.mgmt_proto;
const FlightLogEntry = mgmt.FlightLogEntry;
const FlightEventType = mgmt.FlightEventType;

const views = @import("views.zig");

/// 与 main.zig 的退出码契约一致（dump-parse 无法 import main，避免循环依赖）。
const EXIT_USAGE: u8 = 4;

fn dumpUsageError(comptime fmt: []const u8, args: anytype) noreturn {
    out.err("错误: " ++ fmt ++ "\n", args);
    out.err("使用 --help 查看详细用法\n", .{});
    std.process.exit(EXIT_USAGE);
}

/// dump-parse 子命令参数解析结果。
///
/// 旧实现把解析写在 `noreturn dumpUsageError/exit` 流程里：参数逻辑一行单测都写不了
/// （原有用例只覆盖 decode），拼错事件名还会静默 0 命中。这里只解析并返回结论，
/// 打印与退出留给调用方。
pub const DumpArgs = struct {
    file_path: []const u8 = "",
    filter: DumpFilter = .{},
    /// `--filter` 给了未知事件名：非 null 即用法错误（指向 args 内存，不额外分配）。
    bad_event: ?[]const u8 = null,
    /// 非空即用法错误。
    error_message: []const u8 = "",

    pub fn failed(self: DumpArgs) bool {
        return self.bad_event != null or self.error_message.len > 0;
    }
};

/// 解析 `dump-parse <file> [--filter|--conn|--since|--until|--last|--limit]`。
pub fn parseDumpArgs(args: []const []const u8) DumpArgs {
    var out_args = DumpArgs{};
    if (args.len == 0) {
        out_args.error_message = "请指定 dump 文件路径，例如: zlstack-cli dump-parse /var/log/zlstack/crash_flight_recorder.dump";
        return out_args;
    }
    out_args.file_path = args[0];

    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--filter")) {
            idx += 1;
            if (idx >= args.len) return err(&out_args, "--filter 需要指定事件类型");
            const name = args[idx];
            if (!isKnownEvent(name)) {
                out_args.bad_event = name;
                return out_args;
            }
            out_args.filter.event = name;
        } else if (std.mem.eql(u8, arg, "--conn")) {
            idx += 1;
            if (idx >= args.len) return err(&out_args, "--conn 需要指定 conn_handle");
            out_args.filter.conn = std.fmt.parseInt(u32, args[idx], 10) catch
                return err(&out_args, "--conn 需要十进制整数");
        } else if (std.mem.eql(u8, arg, "--since") or std.mem.eql(u8, arg, "--since-ns")) {
            idx += 1;
            if (idx >= args.len) return err(&out_args, "--since 需要纳秒时间戳");
            out_args.filter.since_ns = std.fmt.parseInt(u64, args[idx], 10) catch
                return err(&out_args, "--since 需要纳秒整数时间戳");
        } else if (std.mem.eql(u8, arg, "--until") or std.mem.eql(u8, arg, "--until-ns")) {
            idx += 1;
            if (idx >= args.len) return err(&out_args, "--until 需要纳秒时间戳");
            out_args.filter.until_ns = std.fmt.parseInt(u64, args[idx], 10) catch
                return err(&out_args, "--until 需要纳秒整数时间戳");
        } else if (std.mem.eql(u8, arg, "--last")) {
            idx += 1;
            if (idx >= args.len) return err(&out_args, "--last 需要时长（如 5s/500ms/2m）");
            out_args.filter.last_ns = parseDurationNs(args[idx]) orelse
                return err(&out_args, "--last 无法解析时长（支持 ns/us/ms/s/m 后缀）");
        } else if (std.mem.eql(u8, arg, "--limit")) {
            idx += 1;
            if (idx >= args.len) return err(&out_args, "--limit 需要指定条目数");
            const n = std.fmt.parseInt(usize, args[idx], 10) catch
                return err(&out_args, "--limit 需要正整数");
            if (n == 0) return err(&out_args, "--limit 需要正整数");
            out_args.filter.limit = n;
        } else if (isGlobalFlag(arg)) {
            // 全局选项由 main 解析；写在子命令之后会原样出现在本数组，跳过其值以免误判
            if (globalFlagTakesValue(arg)) idx += 1;
        } else {
            return err(&out_args, "无法识别的参数");
        }
    }
    return out_args;
}

fn err(e: *DumpArgs, msg: []const u8) DumpArgs {
    e.error_message = msg;
    return e.*;
}

/// main 已解析的全局选项（写在子命令之后时也会出现在 args 里）。
fn isGlobalFlag(arg: []const u8) bool {
    const flags = [_][]const u8{
        "-j",       "--json",         "--pretty", "--no-color", "--ascii", "--raw",
        "--pager",  "--no-pager",     "-s",       "--sock",     "--color", "--timeout",
        "--output", "--latency-file", "--watch",  "--count",
    };
    for (flags) |f| {
        if (std.mem.eql(u8, arg, f)) return true;
    }
    return false;
}

/// 带参数的全局选项：需同时跳过其值，避免值被当作位置参数。
fn globalFlagTakesValue(arg: []const u8) bool {
    const with_value = [_][]const u8{
        "-s", "--sock", "--color", "--timeout", "--output", "--latency-file", "--watch", "--count",
    };
    for (with_value) |f| {
        if (std.mem.eql(u8, arg, f)) return true;
    }
    return false;
}

/// 向 JSON 缓冲追加可空 u64（null 保持 JSON null）。
fn appendOptU64(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: ?u64) !void {
    if (value) |v| {
        try list.print(allocator, "{d}", .{v});
    } else {
        try list.appendSlice(allocator, "null");
    }
}

/// `--filter` 可选事件名名单。与 eventTypeName 一一对应：
/// 名单缺失时 `--filter` 的拼写错误无法被识别，运维会得到「0 条命中」并据此判断
/// 「这类事件没发生」，而真实原因是事件名写错。
pub const KNOWN_EVENTS = [_][]const u8{
    "rx_packet_in",
    "tcp_syn_received",
    "tcp_established",
    "tcp_retrans_timeout",
    "tcp_fast_retx",
    "tcp_rst_sent",
    "tcp_fin_received",
    "spsc_ring_full",
    "umem_exhausted",
    "watchdog_softirq_starved",
    "assertion_failed",
};

pub fn isKnownEvent(name: []const u8) bool {
    for (KNOWN_EVENTS) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

/// 把可选事件名拼成一行，供用法错误提示（不硬编码第二份名单，避免与 KNOWN_EVENTS 漂移）。
pub fn writeKnownEvents(buf: []u8) []const u8 {
    var pos: usize = 0;
    for (KNOWN_EVENTS, 0..) |name, i| {
        const sep: []const u8 = if (i == 0) "" else ", ";
        if (pos + sep.len + name.len > buf.len) break;
        @memcpy(buf[pos..][0..sep.len], sep);
        pos += sep.len;
        @memcpy(buf[pos..][0..name.len], name);
        pos += name.len;
    }
    return buf[0..pos];
}

pub fn eventTypeName(event: FlightEventType) []const u8 {
    return switch (event) {
        .rx_packet_in => "rx_packet_in",
        .tcp_syn_received => "tcp_syn_received",
        .tcp_established => "tcp_established",
        .tcp_retrans_timeout => "tcp_retrans_timeout",
        .tcp_fast_retx => "tcp_fast_retx",
        .tcp_rst_sent => "tcp_rst_sent",
        .tcp_fin_received => "tcp_fin_received",
        .spsc_ring_full => "spsc_ring_full",
        .umem_exhausted => "umem_exhausted",
        .watchdog_softirq_starved => "watchdog_softirq_starved",
        .assertion_failed => "assertion_failed",
        _ => "unknown_event",
    };
}

pub fn formatIpv4(buf: []u8, ip: u32) []const u8 {
    const b0 = @as(u8, @truncate(ip));
    const b1 = @as(u8, @truncate(ip >> 8));
    const b2 = @as(u8, @truncate(ip >> 16));
    const b3 = @as(u8, @truncate(ip >> 24));
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ b0, b1, b2, b3 }) catch "0.0.0.0"; // allow-hardcoded: 格式化失败时的显示兜底
}

pub const DecodedEvent = struct {
    timestamp_ns: u64,
    conn_handle: u32,
    remote_ip: [32]u8,
    remote_ip_len: usize,
    remote_port: u16,
    event_type: []const u8,
    shard_id: u8,
    old_state: u8,
    new_state: u8,
    flags: u8,
    seq_num: u32,
    ack_num: u32,
};

/// 解码过滤器：时间窗为闭区间（纳秒）。
/// `last_ns` 是相对窗口：以文件中最新的有效事件为基准向前回溯。
pub const DumpFilter = struct {
    event: ?[]const u8 = null,
    conn: ?u32 = null,
    since_ns: ?u64 = null,
    until_ns: ?u64 = null,
    last_ns: ?u64 = null,
    limit: usize = 1000,
};

/// 解码结果。`events` 受 limit 限制，`matched` 是全量命中数：
/// 两者不等时说明输出被截断，必须显式告知使用者而非静默丢数据。
pub const DumpResult = struct {
    events: []DecodedEvent,
    scanned: usize = 0,
    matched: usize = 0,
    truncated: bool = false,
    /// 文件长度不是记录大小的整数倍（崩溃时的半截写入）。
    partial_record: bool = false,
    since_ns: ?u64 = null,
    until_ns: ?u64 = null,
    /// 事件码无法识别的条目数（按扫描全量统计，与过滤条件无关）。
    unknown_events: usize = 0,
    /// limit 生效时保留的是「最新 N 条」而不是文件顺序前 N 条。
    kept_newest: bool = false,
};

fn isBlankEntry(entry: FlightLogEntry) bool {
    return entry.timestamp_ns == 0 and entry.conn_handle == 0 and @intFromEnum(entry.event_type) == 0;
}

/// 条目是否命中过滤条件。两遍扫描共用同一判定，避免「计数」与「输出」口径分叉。
fn entryMatches(entry: FlightLogEntry, filter: DumpFilter, since: ?u64, until: ?u64) bool {
    if (isBlankEntry(entry)) return false;
    if (filter.event) |fe| {
        if (!std.mem.eql(u8, fe, eventTypeName(entry.event_type))) return false;
    }
    if (filter.conn) |cf| {
        if (entry.conn_handle != cf) return false;
    }
    if (since) |s| {
        if (entry.timestamp_ns < s) return false;
    }
    if (until) |u| {
        if (entry.timestamp_ns > u) return false;
    }
    return true;
}

/// 事件码不在已知名单内（daemon 侧新增事件而 CLI 未跟进）：可见化而不是静默归类。
fn isUnknownEventName(name: []const u8) bool {
    return std.mem.eql(u8, name, "unknown_event");
}

fn readEntry(bytes: []const u8, index: usize) FlightLogEntry {
    var entry: FlightLogEntry = undefined;
    const off = index * @sizeOf(FlightLogEntry);
    @memcpy(std.mem.asBytes(&entry), bytes[off .. off + @sizeOf(FlightLogEntry)]);
    return entry;
}

/// 解析 `<num>[ns|us|ms|s|m]` 时长（无后缀按纳秒）。非法输入返回 null。
pub fn parseDurationNs(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    // 尾部字母是单位（ns/us/ms/s/m），其余必须是纯数字
    var split = text.len;
    while (split > 0 and std.ascii.isAlphabetic(text[split - 1])) split -= 1;
    const value = std.fmt.parseInt(u64, text[0..split], 10) catch return null;
    const unit = text[split..];
    const scale: u64 = if (unit.len == 0 or std.mem.eql(u8, unit, "ns"))
        1
    else if (std.mem.eql(u8, unit, "us"))
        1_000
    else if (std.mem.eql(u8, unit, "ms"))
        1_000_000
    else if (std.mem.eql(u8, unit, "s"))
        1_000_000_000
    else if (std.mem.eql(u8, unit, "m"))
        60 * 1_000_000_000
    else
        return null;
    return std.math.mul(u64, value, scale) catch null;
}

/// 时间线排序：环形缓冲是「按写入位置回绕」的定长数组，跨过环绕点后文件顺序不再是
/// 时间顺序。模块对外声称提供时间线追踪，就必须按 timestamp 输出，否则跨环绕点的
/// 一次排查看到的是错序因果链（后果显示在原因之前）。相等 timestamp 保持文件顺序（稳定排序）。
fn lessByTimestamp(_: void, a: DecodedEvent, b: DecodedEvent) bool {
    return a.timestamp_ns < b.timestamp_ns;
}

/// 解码全部条目：先按 `last_ns` 求出真实时间窗，再过滤并计数。
///
/// 两遍扫描：第一遍只数命中数（不构造 DecodedEvent），第二遍据此跳过最旧的
/// `matched - limit` 条，保留**最新** limit 条。单遍实现在 limit 生效时留下的恰是
/// 环绕前最旧的一段，而崩溃取证关心的是紧邻崩溃点的尾部事件。
pub fn decodeDumpEntries(allocator: std.mem.Allocator, bytes: []const u8, filter: DumpFilter) !DumpResult {
    const entry_size = @sizeOf(FlightLogEntry);
    const count = bytes.len / entry_size;

    var since = filter.since_ns;
    const until = filter.until_ns;
    if (filter.last_ns) |window| {
        var newest: ?u64 = null;
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const entry = readEntry(bytes, k);
            if (isBlankEntry(entry)) continue;
            if (newest == null or entry.timestamp_ns > newest.?) newest = entry.timestamp_ns;
        }
        if (newest) |n| {
            const lower = if (n > window) n - window else 0;
            since = if (since) |explicit| @max(explicit, lower) else lower;
        }
    }

    // 第一遍：全量命中数 + 未识别事件码计数（未知事件按扫描全量统计，与过滤无关：
    // 它是「daemon abi 比 CLI 新」的信号，被过滤条件掩盖就会漏报）
    var matched: usize = 0;
    var unknown_events: usize = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const entry = readEntry(bytes, i);
        if (isBlankEntry(entry)) continue;
        if (isUnknownEventName(eventTypeName(entry.event_type))) unknown_events += 1;
        if (entryMatches(entry, filter, since, until)) matched += 1;
    }

    // 保留最新 limit 条：先跳过最旧的 skip 条
    const skip = if (matched > filter.limit) matched - filter.limit else 0;

    var list = std.ArrayList(DecodedEvent).empty;
    errdefer list.deinit(allocator);

    var skipped: usize = 0;
    i = 0;
    while (i < count) : (i += 1) {
        const entry = readEntry(bytes, i);
        if (!entryMatches(entry, filter, since, until)) continue;
        if (skipped < skip) {
            skipped += 1;
            continue;
        }

        var ip_buf: [32]u8 = undefined;
        const ip_str = formatIpv4(&ip_buf, entry.remote_ip);

        var decoded: DecodedEvent = .{
            .timestamp_ns = entry.timestamp_ns,
            .conn_handle = entry.conn_handle,
            .remote_ip = undefined,
            .remote_ip_len = ip_str.len,
            .remote_port = entry.remote_port,
            .event_type = eventTypeName(entry.event_type),
            .shard_id = entry.shard_id,
            .old_state = entry.old_state,
            .new_state = entry.new_state,
            .flags = entry.flags,
            .seq_num = entry.seq_num,
            .ack_num = entry.ack_num,
        };
        @memcpy(decoded.remote_ip[0..ip_str.len], ip_str);

        try list.append(allocator, decoded);
    }

    std.mem.sort(DecodedEvent, list.items, {}, lessByTimestamp);

    const kept = list.items.len;
    return .{
        .events = try list.toOwnedSlice(allocator),
        .scanned = count,
        .matched = matched,
        .truncated = matched > kept,
        .partial_record = bytes.len % entry_size != 0,
        .since_ns = since,
        .until_ns = until,
        .unknown_events = unknown_events,
        .kept_newest = skip > 0,
    };
}

/// 兼容入口：只要事件列表（丢弃截断/时间窗元数据）。
pub fn parseDumpEntries(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    filter_event: ?[]const u8,
    conn_filter: ?u32,
    limit: usize,
) ![]DecodedEvent {
    const result = try decodeDumpEntries(allocator, bytes, .{
        .event = filter_event,
        .conn = conn_filter,
        .limit = limit,
    });
    return result.events;
}

/// 组装 dump-parse 的 JSON data 段。
/// 旧实现每段 `catch {}`：任一分配失败就继续往下走，最终把**非法 JSON**交给消费方
/// （jq 报错而非拿到结构化结论）。这里向上传播错误，由调用方整封降级。
fn renderDumpJson(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    result: DumpResult,
    filter: DumpFilter,
    read_capped: bool,
) !void {
    try buf.print(allocator, "{{\"total_events\":{d},\"scanned\":{d},\"matched\":{d},\"truncated\":{},\"kept_newest\":{},\"limit\":{d},\"partial_record\":{},\"read_capped\":{},\"unknown_events\":{d},\"window\":{{\"since_ns\":", .{
        result.events.len,
        result.scanned,
        result.matched,
        result.truncated,
        result.kept_newest,
        filter.limit,
        result.partial_record,
        read_capped,
        result.unknown_events,
    });
    try appendOptU64(buf, allocator, result.since_ns);
    try buf.print(allocator, ",\"until_ns\":", .{});
    try appendOptU64(buf, allocator, result.until_ns);
    try buf.appendSlice(allocator, "},\"events\":[");
    for (result.events, 0..) |ev, i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.print(
            allocator,
            "{{\"timestamp_ns\":{d},\"conn_handle\":{d},\"remote_ip\":\"{s}\",\"remote_port\":{d},\"event_type\":\"{s}\",\"shard_id\":{d},\"old_state\":{d},\"new_state\":{d},\"flags\":{d},\"seq_num\":{d},\"ack_num\":{d}}}",
            .{
                ev.timestamp_ns,
                ev.conn_handle,
                ev.remote_ip[0..ev.remote_ip_len],
                ev.remote_port,
                ev.event_type,
                ev.shard_id,
                ev.old_state,
                ev.new_state,
                ev.flags,
                ev.seq_num,
                ev.ack_num,
            },
        );
    }
    try buf.appendSlice(allocator, "]}");
}

pub fn executeDumpParse(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    is_json: bool,
) !void {
    // P1#9: --help 参数提示
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            out.print(
                \\zlstack-cli dump-parse: 解析离线 16MB 崩溃飞行记录仪黑匣子快照
                \\
                \\用法:
                \\  zlstack-cli dump-parse <file> [选项]
                \\
                \\参数:
                \\  <file>                  黑匣子快照文件路径 (如 /var/log/zlstack/crash_flight_recorder.dump)
                \\
                \\选项:
                \\  --filter <event_type>   按事件类型过滤 (如 tcp_syn_received, tcp_established, spsc_ring_full)
                \\  --conn <handle>         按 conn_handle 过滤 (十进制数字)
                \\  --since <ns>            只显示 timestamp_ns >= <ns> 的事件 (闭区间)
                \\  --until <ns>            只显示 timestamp_ns <= <ns> 的事件 (闭区间)
                \\  --last <duration>       只显示最新事件之前的 <duration> 时间窗 (如 5s / 500ms / 2m)
                \\  --limit <n>             限制输出条目数 (默认: 1000；超出会显式提示截断)
                \\  -h, --help              显示此帮助信息
                \\
                \\示例:
                \\  zlstack-cli dump-parse /var/log/zlstack/crash.dump
                \\  zlstack-cli dump-parse /var/log/zlstack/crash.dump --filter tcp_syn_received
                \\  zlstack-cli dump-parse /var/log/zlstack/crash.dump --conn 42 --limit 100
                \\  zlstack-cli dump-parse /var/log/zlstack/crash.dump --last 5s
                \\
            , .{});
            return;
        }
    }

    const parsed = parseDumpArgs(args);
    if (parsed.bad_event) |bad| {
        var list_buf: [512]u8 = undefined;
        dumpUsageError("--filter 值 '{s}' 不是已知事件类型。可选值: {s}", .{ bad, writeKnownEvents(&list_buf) });
    }
    if (parsed.error_message.len > 0) {
        dumpUsageError("{s}（使用 --help 查看详细用法）", .{parsed.error_message});
    }
    const file_path = parsed.file_path;
    const filter = parsed.filter;

    // 黑匣子为 16MB 定长环；读取上限留两倍余量，超限必须显式告知（不静默截断）
    const max_bytes: usize = 64 * 1024 * 1024;
    const content = views.readFileAlloc(allocator, file_path, max_bytes) orelse {
        if (is_json) {
            views.printJsonEnvelope("dump-parse", "{\"error\":\"file_open_failed\",\"events\":[]}");
        } else {
            out.err("错误: 无法打开或读取黑匣子快照文件: {s}\n", .{file_path});
        }
        std.process.exit(EXIT_USAGE);
    };
    defer allocator.free(content);
    const read_capped = content.len == max_bytes;

    const result = try decodeDumpEntries(allocator, content, filter);
    defer allocator.free(result.events);
    const events = result.events;

    if (is_json) {
        var data_buf = std.ArrayList(u8).empty;
        defer data_buf.deinit(allocator);
        renderDumpJson(allocator, &data_buf, result, filter, read_capped) catch {
            // 半截 JSON 比没有 JSON 更坏：整封回落，消费方至少还能判读
            views.printJsonEnvelope("dump-parse", "{\"error\":\"alloc_failed\",\"events\":[]}");
            return;
        };
        views.printJsonEnvelope("dump-parse", data_buf.items);
    } else {
        out.print("\n====================================================================================================\n", .{});
        out.print("  [ZLStack 崩溃黑匣子快照解析] Crash FlightLog Recorder Decoder\n", .{});
        out.print("  文件路径: {s}\n", .{file_path});
        out.print("  扫描记录: {d} 条  |  命中: {d} 条  |  输出: {d} 条\n", .{ result.scanned, result.matched, events.len });
        if (result.since_ns != null or result.until_ns != null) {
            out.print("  时间窗:   since=", .{});
            if (result.since_ns) |v| out.print("{d}", .{v}) else out.print("不限", .{});
            out.print(" until=", .{});
            if (result.until_ns) |v| out.print("{d}", .{v}) else out.print("不限", .{});
            out.print("（闭区间，纳秒）\n", .{});
        }
        out.print("====================================================================================================\n\n", .{});
        out.print("  {s:<5} {s:<20} {s:<6} {s:<10} {s:<22} {s:<24} {s:<12} {s}\n", .{
            "#", "TIMESTAMP(ns)", "SHARD", "CONN", "REMOTE_ADDR", "EVENT_TYPE", "STATE", "SEQ/ACK",
        });
        out.print("  {s}\n", .{"-" ** 110});

        for (events, 0..) |ev, i| {
            var addr_buf: [40]u8 = undefined;
            const addr_str = std.fmt.bufPrint(&addr_buf, "{s}:{d}", .{ ev.remote_ip[0..ev.remote_ip_len], ev.remote_port }) catch "N/A";
            var state_buf: [32]u8 = undefined;
            const state_str = std.fmt.bufPrint(&state_buf, "{d} -> {d}", .{ ev.old_state, ev.new_state }) catch "N/A";
            var seq_buf: [32]u8 = undefined;
            const seq_str = std.fmt.bufPrint(&seq_buf, "{d}/{d}", .{ ev.seq_num, ev.ack_num }) catch "N/A";

            out.print("  {d:<5} {d:<20} {d:<6} 0x{x:<8} {s:<22} {s:<24} {s:<12} {s}\n", .{
                i + 1,
                ev.timestamp_ns,
                ev.shard_id,
                ev.conn_handle,
                addr_str,
                ev.event_type,
                state_str,
                seq_str,
            });
        }

        if (result.truncated) {
            out.print("\n  {s}{s}[⚠ 输出截断]{s} 仅显示**最新** {d} 条（共 {d} 条命中，已按时间线升序）：用 --limit 调整，或用 --since/--until/--last 缩小时间窗\n", .{
                format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset), events.len, result.matched,
            });
        }
        if (result.unknown_events > 0) {
            out.print("\n  {s}{s}[⚠ 事件码未识别]{s} {d} 条记录的事件类型不在 CLI 名单内（按 unknown_event 显示）：daemon 可能新增事件而 CLI 未跟进\n", .{
                format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset), result.unknown_events,
            });
        }
        if (result.partial_record) {
            out.print("\n  {s}{s}[⚠ 尾部残片]{s} 文件长度不是记录大小 {d} 字节的整数倍：末尾 {d} 字节可能是崩溃时的半截写入，已忽略\n", .{
                format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset), @sizeOf(FlightLogEntry), content.len % @sizeOf(FlightLogEntry),
            });
        }
        if (read_capped) {
            out.print("\n  {s}{s}[⚠ 读取上限]{s} 文件超过 {d} MiB 读取上限，仅解析了前 {d} MiB\n", .{
                format.ansi(.yellow), format.ansi(.bold), format.ansi(.reset), max_bytes / (1024 * 1024), content.len / (1024 * 1024),
            });
        }
    }
}

test "dump_parser: synthetic flightlog decode" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var entries: [2]FlightLogEntry = undefined;
    entries[0] = .{
        .timestamp_ns = 1727871234000,
        .conn_handle = 0x01,
        .remote_ip = 0x0100007F, // 127.0.0.1
        .remote_port = 8080,
        .event_type = .tcp_syn_received,
        .shard_id = 1,
        .old_state = 0,
        .new_state = 1,
        .flags = 0x02,
        .seq_num = 1000,
        .ack_num = 0,
    };
    entries[1] = .{
        .timestamp_ns = 1727871235000,
        .conn_handle = 0x01,
        .remote_ip = 0x0100007F,
        .remote_port = 8080,
        .event_type = .tcp_established,
        .shard_id = 1,
        .old_state = 1,
        .new_state = 2,
        .flags = 0x10,
        .seq_num = 1001,
        .ack_num = 2000,
    };

    const bytes = std.mem.sliceAsBytes(entries[0..]);
    const decoded = try parseDumpEntries(allocator, bytes, null, null, 10);
    defer allocator.free(decoded);

    try testing.expectEqual(@as(usize, 2), decoded.len);
    try testing.expectEqualStrings("tcp_syn_received", decoded[0].event_type);
    try testing.expectEqualStrings("127.0.0.1", decoded[0].remote_ip[0..decoded[0].remote_ip_len]);
    try testing.expectEqualStrings("tcp_established", decoded[1].event_type);
}

test "P3#24: dump_parser filter by event type" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var entries: [3]FlightLogEntry = undefined;
    entries[0] = .{
        .timestamp_ns = 1000,
        .conn_handle = 1,
        .remote_ip = 0x0100007F,
        .remote_port = 8080,
        .event_type = .tcp_syn_received,
        .shard_id = 0,
        .old_state = 0,
        .new_state = 1,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };
    entries[1] = .{
        .timestamp_ns = 2000,
        .conn_handle = 2,
        .remote_ip = 0x0200007F,
        .remote_port = 9090,
        .event_type = .tcp_established,
        .shard_id = 0,
        .old_state = 1,
        .new_state = 2,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };
    entries[2] = .{
        .timestamp_ns = 3000,
        .conn_handle = 1,
        .remote_ip = 0x0100007F,
        .remote_port = 8080,
        .event_type = .tcp_syn_received,
        .shard_id = 0,
        .old_state = 0,
        .new_state = 1,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };

    const bytes = std.mem.sliceAsBytes(entries[0..]);

    // P3#24: 按事件类型过滤 tcp_syn_received
    const filtered = try parseDumpEntries(allocator, bytes, "tcp_syn_received", null, 100);
    defer allocator.free(filtered);
    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqualStrings("tcp_syn_received", filtered[0].event_type);
    try testing.expectEqualStrings("tcp_syn_received", filtered[1].event_type);

    // 过滤 tcp_established
    const filtered2 = try parseDumpEntries(allocator, bytes, "tcp_established", null, 100);
    defer allocator.free(filtered2);
    try testing.expectEqual(@as(usize, 1), filtered2.len);
    try testing.expectEqualStrings("tcp_established", filtered2[0].event_type);
}

test "P3#24: dump_parser filter by conn_handle" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var entries: [3]FlightLogEntry = undefined;
    entries[0] = .{
        .timestamp_ns = 1000,
        .conn_handle = 42,
        .remote_ip = 0x0100007F,
        .remote_port = 8080,
        .event_type = .tcp_syn_received,
        .shard_id = 0,
        .old_state = 0,
        .new_state = 1,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };
    entries[1] = .{
        .timestamp_ns = 2000,
        .conn_handle = 99,
        .remote_ip = 0x0200007F,
        .remote_port = 9090,
        .event_type = .tcp_established,
        .shard_id = 0,
        .old_state = 1,
        .new_state = 2,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };
    entries[2] = .{
        .timestamp_ns = 3000,
        .conn_handle = 42,
        .remote_ip = 0x0100007F,
        .remote_port = 8080,
        .event_type = .tcp_fin_received,
        .shard_id = 0,
        .old_state = 2,
        .new_state = 3,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };

    const bytes = std.mem.sliceAsBytes(entries[0..]);

    // P3#24: 按 conn_handle=42 过滤
    const filtered = try parseDumpEntries(allocator, bytes, null, 42, 100);
    defer allocator.free(filtered);
    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqual(@as(u32, 42), filtered[0].conn_handle);
    try testing.expectEqual(@as(u32, 42), filtered[1].conn_handle);

    // 按 conn_handle=99 过滤
    const filtered2 = try parseDumpEntries(allocator, bytes, null, 99, 100);
    defer allocator.free(filtered2);
    try testing.expectEqual(@as(usize, 1), filtered2.len);
    try testing.expectEqual(@as(u32, 99), filtered2[0].conn_handle);

    // 同时过滤 event_type 和 conn_handle
    const filtered3 = try parseDumpEntries(allocator, bytes, "tcp_syn_received", 42, 100);
    defer allocator.free(filtered3);
    try testing.expectEqual(@as(usize, 1), filtered3.len);
    try testing.expectEqual(@as(u32, 42), filtered3[0].conn_handle);
    try testing.expectEqualStrings("tcp_syn_received", filtered3[0].event_type);
}

test "P3#24: dump_parser limit parameter" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var entries: [5]FlightLogEntry = undefined;
    for (&entries, 0..) |*e, i| {
        e.* = .{
            .timestamp_ns = @intCast(i + 1),
            .conn_handle = @intCast(i),
            .remote_ip = 0x0100007F,
            .remote_port = 8080,
            .event_type = .tcp_syn_received,
            .shard_id = 0,
            .old_state = 0,
            .new_state = 1,
            .flags = 0,
            .seq_num = 0,
            .ack_num = 0,
        };
    }

    const bytes = std.mem.sliceAsBytes(entries[0..]);

    // P3#24: limit=3
    const limited = try parseDumpEntries(allocator, bytes, null, null, 3);
    defer allocator.free(limited);
    try testing.expectEqual(@as(usize, 3), limited.len);
}

test "P3#24: dump_parser skips zero entries" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var entries: [3]FlightLogEntry = undefined;
    // 第一个全零
    entries[0] = .{
        .timestamp_ns = 0,
        .conn_handle = 0,
        .remote_ip = 0,
        .remote_port = 0,
        .event_type = @enumFromInt(0),
        .shard_id = 0,
        .old_state = 0,
        .new_state = 0,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };
    // 第二个有效
    entries[1] = .{
        .timestamp_ns = 1000,
        .conn_handle = 1,
        .remote_ip = 0x0100007F,
        .remote_port = 8080,
        .event_type = .tcp_syn_received,
        .shard_id = 0,
        .old_state = 0,
        .new_state = 1,
        .flags = 0,
        .seq_num = 0,
        .ack_num = 0,
    };
    // 第三个全零
    entries[2] = std.mem.zeroes(FlightLogEntry);

    const bytes = std.mem.sliceAsBytes(entries[0..]);
    const decoded = try parseDumpEntries(allocator, bytes, null, null, 100);
    defer allocator.free(decoded);

    // 只应有 1 条有效记录
    try testing.expectEqual(@as(usize, 1), decoded.len);
    try testing.expectEqualStrings("tcp_syn_received", decoded[0].event_type);
}

test "dump_parser: parseDurationNs parses units and rejects garbage" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u64, 1000), parseDurationNs("1000"));
    try testing.expectEqual(@as(?u64, 1000), parseDurationNs("1000ns"));
    try testing.expectEqual(@as(?u64, 1_000_000), parseDurationNs("1000us"));
    try testing.expectEqual(@as(?u64, 5_000_000), parseDurationNs("5ms"));
    try testing.expectEqual(@as(?u64, 5_000_000_000), parseDurationNs("5s"));
    try testing.expectEqual(@as(?u64, 120_000_000_000), parseDurationNs("2m"));
    try testing.expectEqual(@as(?u64, null), parseDurationNs(""));
    try testing.expectEqual(@as(?u64, null), parseDurationNs("s"));
    try testing.expectEqual(@as(?u64, null), parseDurationNs("1.5s"));
    try testing.expectEqual(@as(?u64, null), parseDurationNs("5x"));
}

test "dump_parser: parseDumpArgs 覆盖各选项，且不再在解析里 exit" {
    const testing = std.testing;

    const ok = parseDumpArgs(&.{ "crash.dump", "--filter", "tcp_syn_received", "--conn", "42", "--last", "5s", "--limit", "10" });
    try testing.expect(!ok.failed());
    try testing.expectEqualStrings("crash.dump", ok.file_path);
    try testing.expectEqualStrings("tcp_syn_received", ok.filter.event orelse "none");
    try testing.expectEqual(@as(?u32, 42), ok.filter.conn);
    try testing.expectEqual(@as(?u64, 5_000_000_000), ok.filter.last_ns);
    try testing.expectEqual(@as(usize, 10), ok.filter.limit);

    // 等号形式同样支持：--since/--until 的 -ns 后缀别名保持兼容
    const win = parseDumpArgs(&.{ "a.dump", "--since-ns", "2000", "--until", "4000" });
    try testing.expect(!win.failed());
    try testing.expectEqual(@as(?u64, 2000), win.filter.since_ns);
    try testing.expectEqual(@as(?u64, 4000), win.filter.until_ns);

    // 缺文件 / 缺值 / 非数字 / limit 0 都必须是「可测的返回值」而不是 noreturn
    try testing.expect(parseDumpArgs(&.{}).failed());
    try testing.expectEqualStrings("--filter 需要指定事件类型", parseDumpArgs(&.{ "a.dump", "--filter" }).error_message);
    try testing.expectEqualStrings("--conn 需要十进制整数", parseDumpArgs(&.{ "a.dump", "--conn", "x" }).error_message);
    try testing.expectEqualStrings("--limit 需要正整数", parseDumpArgs(&.{ "a.dump", "--limit", "0" }).error_message);
    try testing.expectEqualStrings("无法识别的参数", parseDumpArgs(&.{ "a.dump", "--nope" }).error_message);

    // 全局选项写在子命令之后：连同其值一起跳过，不被误判为无法识别的参数
    const g = parseDumpArgs(&.{ "a.dump", "--json", "-s", "/tmp/x.sock", "--limit", "5" });
    try testing.expect(!g.failed());
    try testing.expectEqual(@as(usize, 5), g.filter.limit);
}

test "dump_parser: --filter 拼错事件名不再静默 0 命中" {
    const testing = std.testing;
    const bad = parseDumpArgs(&.{ "a.dump", "--filter", "tcp_syn_recieved" });
    try testing.expectEqualStrings("tcp_syn_recieved", bad.bad_event orelse "none");
    try testing.expect(bad.failed());

    var buf: [512]u8 = undefined;
    const listed = writeKnownEvents(&buf);
    // 提示里必须能看见正确拼写，否则使用者无从纠正
    try testing.expect(std.mem.indexOf(u8, listed, "tcp_syn_received") != null);
    try testing.expect(isKnownEvent("assertion_failed"));
    try testing.expect(!isKnownEvent(""));
}

test "dump_parser: 跨环绕点按 timestamp 输出时间线（而不是文件顺序）" {
    const testing = std.testing;
    const allocator = testing.allocator;
    // 模拟环形缓冲：写入已回绕，文件顺序是 3000 → 1000 → 2000
    var entries: [3]FlightLogEntry = undefined;
    const ts = [_]u64{ 3_000, 1_000, 2_000 };
    for (&entries, 0..) |*e, i| {
        e.* = .{
            .timestamp_ns = ts[i],
            .conn_handle = @intCast(i),
            .remote_ip = 0x0100007F,
            .remote_port = 8080,
            .event_type = .tcp_syn_received,
            .shard_id = 0,
            .old_state = 0,
            .new_state = 1,
            .flags = 0,
            .seq_num = 0,
            .ack_num = 0,
        };
    }
    const result = try decodeDumpEntries(allocator, std.mem.sliceAsBytes(entries[0..]), .{});
    defer allocator.free(result.events);

    try testing.expectEqual(@as(usize, 3), result.events.len);
    try testing.expectEqual(@as(u64, 1_000), result.events[0].timestamp_ns);
    try testing.expectEqual(@as(u64, 2_000), result.events[1].timestamp_ns);
    try testing.expectEqual(@as(u64, 3_000), result.events[2].timestamp_ns);
    try testing.expect(!result.kept_newest); // 未截断
}

test "dump_parser: limit 保留的是最新 N 条（崩溃取证看尾部）" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var entries: [5]FlightLogEntry = undefined;
    makeTimeline(entries[0..]); // ts 1000..5000，文件顺序即时间顺序
    const result = try decodeDumpEntries(allocator, std.mem.sliceAsBytes(entries[0..]), .{ .limit = 2 });
    defer allocator.free(result.events);

    try testing.expectEqual(@as(usize, 2), result.events.len);
    try testing.expectEqual(@as(usize, 5), result.matched);
    try testing.expect(result.truncated);
    try testing.expect(result.kept_newest);
    // 旧实现留下的是最旧的 1000/2000；紧邻崩溃点的 4000/5000 才是需要的证据
    try testing.expectEqual(@as(u64, 4_000), result.events[0].timestamp_ns);
    try testing.expectEqual(@as(u64, 5_000), result.events[1].timestamp_ns);
}

test "dump_parser: 未识别事件码被计数并显示为 unknown_event" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var entries: [2]FlightLogEntry = undefined;
    makeTimeline(entries[0..]);
    entries[1].event_type = @enumFromInt(200); // daemon 新增、CLI 名单里没有

    const result = try decodeDumpEntries(allocator, std.mem.sliceAsBytes(entries[0..]), .{});
    defer allocator.free(result.events);

    try testing.expectEqual(@as(usize, 1), result.unknown_events);
    try testing.expectEqualStrings("unknown_event", result.events[1].event_type);
}

test "dump_parser: renderDumpJson 输出可判读的完整对象" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var entries: [2]FlightLogEntry = undefined;
    makeTimeline(entries[0..]);
    const result = try decodeDumpEntries(allocator, std.mem.sliceAsBytes(entries[0..]), .{});
    defer allocator.free(result.events);

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try renderDumpJson(allocator, &buf, result, .{}, false);
    // 交给 std.json 复核：手写的 data 段一旦漏括号，消费方只会在解析阶段炸
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, buf.items, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("events") != null);
    try testing.expect(parsed.value.object.get("kept_newest") != null);
    try testing.expect(parsed.value.object.get("window") != null);
}

/// 构造 timestamp = 1000,2000,...,n*1000 的合成 dump。
fn makeTimeline(entries: []FlightLogEntry) void {
    for (entries, 0..) |*e, i| {
        e.* = .{
            .timestamp_ns = @intCast((i + 1) * 1000),
            .conn_handle = @intCast(i),
            .remote_ip = 0x0100007F,
            .remote_port = 8080,
            .event_type = .tcp_syn_received,
            .shard_id = 0,
            .old_state = 0,
            .new_state = 1,
            .flags = 0,
            .seq_num = 0,
            .ack_num = 0,
        };
    }
}

test "dump_parser: --since/--until window is inclusive" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var entries: [5]FlightLogEntry = undefined;
    makeTimeline(entries[0..]);
    const bytes = std.mem.sliceAsBytes(entries[0..]);

    const result = try decodeDumpEntries(allocator, bytes, .{ .since_ns = 2000, .until_ns = 4000 });
    defer allocator.free(result.events);

    try testing.expectEqual(@as(usize, 3), result.events.len);
    try testing.expectEqual(@as(usize, 3), result.matched);
    try testing.expectEqual(@as(usize, 5), result.scanned);
    try testing.expectEqual(@as(u64, 2000), result.events[0].timestamp_ns);
    try testing.expectEqual(@as(u64, 4000), result.events[2].timestamp_ns);
    try testing.expect(!result.truncated);
}

test "dump_parser: --last anchors window at newest event" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var entries: [5]FlightLogEntry = undefined;
    makeTimeline(entries[0..]); // 1000..5000
    const bytes = std.mem.sliceAsBytes(entries[0..]);

    const result = try decodeDumpEntries(allocator, bytes, .{ .last_ns = 2000 });
    defer allocator.free(result.events);

    // 5000 - 2000 = 3000 起，含 3000/4000/5000
    try testing.expectEqual(@as(usize, 3), result.events.len);
    try testing.expectEqual(@as(?u64, 3000), result.since_ns);
    try testing.expectEqual(@as(u64, 3000), result.events[0].timestamp_ns);
}

test "dump_parser: truncation reports true match count" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var entries: [5]FlightLogEntry = undefined;
    makeTimeline(entries[0..]);
    const bytes = std.mem.sliceAsBytes(entries[0..]);

    const result = try decodeDumpEntries(allocator, bytes, .{ .limit = 2 });
    defer allocator.free(result.events);

    try testing.expectEqual(@as(usize, 2), result.events.len);
    try testing.expectEqual(@as(usize, 5), result.matched);
    try testing.expect(result.truncated);
    try testing.expect(!result.partial_record);
}

test "dump_parser: partial trailing record is flagged, not parsed" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var entries: [2]FlightLogEntry = undefined;
    makeTimeline(entries[0..]);
    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(allocator);
    try raw.appendSlice(allocator, std.mem.sliceAsBytes(entries[0..]));
    try raw.appendSlice(allocator, "ab"); // 半截写入的尾部

    const result = try decodeDumpEntries(allocator, raw.items, .{});
    defer allocator.free(result.events);

    try testing.expectEqual(@as(usize, 2), result.events.len);
    try testing.expect(result.partial_record);
}
