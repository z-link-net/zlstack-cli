//! JSON 信封、实例身份与跨仓 schema 契约。
//!
//! 从 views/common.zig 拆出（可维护性重构）。信封是对外机器可读契约：
//! data 段非法时降级为错误标记，分配失败时回落到编译期字面量，保证整行永远是合法 JSON。

const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const Client = @import("../client.zig").Client;
const text = @import("common_text.zig");
const query_transport = @import("query_transport.zig");
const classifyDaemonReply = query_transport.classifyDaemonReply;
const jsonEscapeAlloc = text.jsonEscapeAlloc;
const isEmbeddableJson = text.isEmbeddableJson;
const prettyPrintJson = text.prettyPrintJson;

/// 结构化错误信封：JSON 模式下脚本可直接读 error.code/errno/exit_code。
pub fn printJsonError(command: []const u8, code: []const u8, message: []const u8, errno: i32, exit_code: u8) void {
    var buf: [512]u8 = undefined;
    const data = std.fmt.bufPrint(
        &buf,
        "{{\"status\":\"error\",\"error\":{{\"code\":\"{s}\",\"message\":\"{s}\",\"errno\":{d},\"exit_code\":{d}}}}}",
        .{ code, message, errno, exit_code },
    ) catch "{\"status\":\"error\"}";
    printJsonEnvelope(command, data);
}

/// JSON 模式下的降级摘要：写到 stderr，避免与 stdout 上已输出的数据视图混流。
pub fn printJsonErrorStderr(command: []const u8, code: []const u8, message: []const u8, errno: i32, exit_code: u8) void {
    var data_buf: [512]u8 = undefined;
    const data = std.fmt.bufPrint(
        &data_buf,
        "{{\"status\":\"degraded\",\"error\":{{\"code\":\"{s}\",\"message\":\"{s}\",\"errno\":{d},\"exit_code\":{d}}}}}",
        .{ code, message, errno, exit_code },
    ) catch "{\"status\":\"degraded\"}";

    const allocator = std.heap.page_allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    buildEnvelope(allocator, &buf, command, data, currentMilliTimestamp()) catch {
        out.err("{s}\n", .{ALLOC_FAILED_ENVELOPE});
        return;
    };
    out.err("{s}\n", .{buf.items});
}

pub fn printJsonUnreachable(command: []const u8, sock_path: []const u8) void {
    var buf: [512]u8 = undefined;
    const e = @import("../client.zig").lastErrno();
    const h = query_transport.queryHealth();
    const reason = query_transport.classifyUnreachable(h, e); // 与文本降级行同一分类
    const data = std.fmt.bufPrint(
        &buf,
        "{{\"status\":\"daemon_unreachable\",\"reason\":\"{s}\",\"errno\":{d},\"not_ready_queries\":{d},\"unknown_command_queries\":{d},\"invalid_json_queries\":{d},\"sock_path\":\"{s}\"}}",
        .{ reason.code(), @intFromEnum(e), h.not_ready, h.unknown_cmd, h.invalid_json, sock_path },
    ) catch "{\"status\":\"daemon_unreachable\"}";
    printJsonEnvelope(command, data);
}

/// 返回当前毫秒级 Unix 时间戳。
pub fn currentMilliTimestamp() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

/// P2 #14: JSON 美化缩进开关
var pretty_json_enabled: bool = false;
/// P2 #14: 启用/禁用 JSON 美化缩出
pub fn setPrettyJson(enabled: bool) void {
    pretty_json_enabled = enabled;
}

/// 实例身份：多实例/多主机采集时，JSON 信封必须能溯源到具体 daemon。
/// 未探测到时字段为 null，不得臆造（尤其是 kernel/zero_copy 这类容易写死的结论）。
pub const InstanceIdentity = struct {
    sock: ?[]const u8 = null,
    pid: ?u64 = null,
    kernel: ?[]const u8 = null,
    backend: ?[]const u8 = null,
    zero_copy: ?bool = null,
    /// daemon 下发的 `Version`（旧 daemon 无此键 → null）
    version: ?[]const u8 = null,
    /// daemon 下发的 `MgmtSchema`：`show` 输出键名口径的契约标识
    mgmt_schema: ?[]const u8 = null,
};

/// CLI 能正确解释的 daemon `show` 视图 schema（与 zlstack `src/common/version.zig` 对齐）。
/// 改动 daemon 侧键名/单位必须同时 bump 此常量，否则跨仓漂移不可发现。
pub const EXPECTED_MGMT_SCHEMA = "zlstack.mgmt/v1";

/// daemon 契约身份与 CLI 期望的关系（纯函数，便于单测）。
pub const SchemaDrift = enum {
    /// 一致：CLI 按键名解释的口径与 daemon 下发的一致
    match,
    /// 不一致：必须告警，渲染值可能按旧口径误读
    mismatch,
    /// daemon 未下发 schema（版本较旧）：不能假定一致，只能提示“未声明”
    unpublished,
};

pub fn classifySchema(actual: ?[]const u8) SchemaDrift {
    const got = actual orelse return .unpublished;
    return if (std.mem.eql(u8, got, EXPECTED_MGMT_SCHEMA)) .match else .mismatch;
}

/// 漂移告警写入 stderr（不污染 stdout/JSON）；每进程只报一次。
var schema_drift_reported = false;

pub fn reportSchemaDrift(actual: ?[]const u8) void {
    switch (classifySchema(actual)) {
        .match => return,
        .mismatch => {
            if (schema_drift_reported) return;
            schema_drift_reported = true;
            out.err("[!] 契约漂移: daemon 上报 MgmtSchema={s}，CLI 期望 {s}；以下字段的键名/单位可能不一致，请以 zlstack-abi 为准核对后再下结论\n", .{
                actual.?, EXPECTED_MGMT_SCHEMA,
            });
        },
        .unpublished => {
            if (schema_drift_reported) return;
            schema_drift_reported = true;
            out.err("[i] daemon 未下发 Version/MgmtSchema（版本较旧），无法校验字段口径，按旧契约渲染\n", .{});
        },
    }
}

/// 重置漂移告警去重标志（仅供测试使用）。
pub fn resetSchemaDriftReport() void {
    schema_drift_reported = false;
    daemon_not_ready_reported = false;
}

/// 「daemon 活着但 runtime 未初始化」只说一次（每进程）：同一轮里可能有十几个查询撞上。
var daemon_not_ready_reported = false;

fn reportDaemonNotReady() void {
    if (daemon_not_ready_reported) return;
    daemon_not_ready_reported = true;
    out.err("[i] daemon 已连接但 runtime 未初始化（等待第一个 App 注册）：实例身份、契约 schema 与多数 show 视图本轮都读不到；" ++
        "这是「还没有数据」而不是「数据为 0」\n", .{});
}

var g_instance: InstanceIdentity = .{};
var g_instance_sock_buf: [107]u8 = undefined; // sockaddr_un.sun_path 上限
var g_instance_kernel_buf: [64]u8 = undefined;
var g_instance_backend_buf: [32]u8 = undefined;
var g_instance_version_buf: [32]u8 = undefined;
var g_instance_schema_buf: [48]u8 = undefined;

pub fn instanceIdentity() InstanceIdentity {
    return g_instance;
}

pub fn setInstanceSock(path: []const u8) void {
    if (path.len == 0 or path.len > g_instance_sock_buf.len) return;
    @memcpy(g_instance_sock_buf[0..path.len], path);
    g_instance.sock = g_instance_sock_buf[0..path.len];
}

/// 把 daemon 下发的字符串字段存入静态缓冲。
/// 过长时返回 null（视为不可信），禁止旧实现的静默截断把身份写坏。
pub fn stashIdentity(dst: []u8, src: []const u8) ?[]const u8 {
    if (src.len == 0 or src.len > dst.len) return null;
    @memcpy(dst[0..src.len], src);
    return dst[0..src.len];
}

/// 从 `show info` 响应提取 pid/kernel/backend/zero_copy/version/schema；字段缺失保持 null。
/// 不走 queryUds：身份探测失败不应计入遥测健康度（否则会改变退出码）。
pub fn probeInstanceIdentity(allocator: std.mem.Allocator, sock_path: []const u8) void {
    g_instance = .{ .sock = g_instance.sock };
    var c = Client.connect(allocator, sock_path) catch return;
    defer c.deinit();
    const resp = c.sendCommand("show info") catch return;
    defer allocator.free(resp);
    if (@import("../client.zig").lastResponseTruncated()) return;

    // `show info` 不是 runtime-free 子命令：第一个 App 注册前它回的也是状态横幅。
    // 必须先定性再提身份：旧实现把横幅当 info 解析 → 一个字段都提不到 → 报「daemon
    // 未下发 Version/MgmtSchema（版本较旧）」，把「还没就绪」误诊成「版本老」。
    switch (classifyDaemonReply(resp)) {
        .telemetry => {},
        .runtime_not_ready => {
            reportDaemonNotReady();
            return;
        },
        .unknown_command => {
            if (daemon_not_ready_reported) return;
            daemon_not_ready_reported = true;
            out.err("[i] daemon 不承认 `show info`（较旧版本）：实例身份与契约 schema 无法建立，按旧契约渲染\n", .{});
            return;
        },
    }

    g_instance.pid = format.parseKvIntOpt(resp, "Pid");
    if (format.parseKvString(resp, "Kernel")) |kernel| {
        g_instance.kernel = stashIdentity(&g_instance_kernel_buf, kernel);
    }
    if (format.parseKvString(resp, "Backend")) |backend| {
        g_instance.backend = stashIdentity(&g_instance_backend_buf, backend);
    }
    if (format.parseKvString(resp, "ZeroCopyConfigured")) |zc| {
        g_instance.zero_copy = std.mem.eql(u8, zc, "true");
    }
    if (format.parseKvString(resp, "Version")) |ver| {
        g_instance.version = stashIdentity(&g_instance_version_buf, ver);
    }
    if (format.parseKvString(resp, "MgmtSchema")) |schema| {
        g_instance.mgmt_schema = stashIdentity(&g_instance_schema_buf, schema);
    }
    // 跨仓契约校验：不一致只告警，不改数据（伪装修正会掉入更大的错误结论）
    reportSchemaDrift(g_instance.mgmt_schema);
}

/// 把实例身份写成 JSON 片段（键序固定，无尾逗号）。
/// 追加一个 JSON 字符串值：动态转义，绝不截断。
/// 旧写法是固定 `[256]u8` 缓冲 + `jsonEscapeCopy` 再 `@min` 夹长度——越界时输出
/// 「看着合法但内容被砍掉」的字符串，消费方无从发现。
pub fn appendJsonStringValue(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    const esc = try jsonEscapeAlloc(allocator, s);
    defer allocator.free(esc);
    try buf.append(allocator, '"');
    try buf.appendSlice(allocator, esc);
    try buf.append(allocator, '"');
}

/// 把已探测到的实例身份追加为 `instance` 对象。缺省字段一律输出 JSON null
/// （而不是空串或 0），消费方才能区分「没探到」与「探到但为 0」。
fn appendInstanceJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    const id = g_instance;

    try buf.appendSlice(allocator, "{\"sock\":");
    if (id.sock) |sock| {
        try appendJsonStringValue(buf, allocator, sock);
    } else {
        try buf.appendSlice(allocator, "null");
    }

    try buf.appendSlice(allocator, ",\"pid\":");
    if (id.pid) |pid| {
        try buf.print(allocator, "{d}", .{pid});
    } else {
        try buf.appendSlice(allocator, "null");
    }

    try buf.appendSlice(allocator, ",\"kernel\":");
    if (id.kernel) |kernel| {
        try appendJsonStringValue(buf, allocator, kernel);
    } else {
        try buf.appendSlice(allocator, "null");
    }

    try buf.appendSlice(allocator, ",\"backend\":");
    if (id.backend) |backend| {
        try appendJsonStringValue(buf, allocator, backend);
    } else {
        try buf.appendSlice(allocator, "null");
    }

    try buf.appendSlice(allocator, ",\"zero_copy\":");
    if (id.zero_copy) |zc| {
        try buf.appendSlice(allocator, if (zc) "true" else "false");
    } else {
        try buf.appendSlice(allocator, "null");
    }

    // 跨仓契约字段：消费方据此判断数据是否由已知 schema 渲染
    try buf.appendSlice(allocator, ",\"daemon_version\":");
    if (id.version) |ver| {
        try appendJsonStringValue(buf, allocator, ver);
    } else {
        try buf.appendSlice(allocator, "null");
    }

    try buf.appendSlice(allocator, ",\"mgmt_schema\":");
    if (id.mgmt_schema) |schema| {
        try appendJsonStringValue(buf, allocator, schema);
    } else {
        try buf.appendSlice(allocator, "null");
    }

    try buf.appendSlice(allocator, ",\"schema_match\":");
    switch (classifySchema(id.mgmt_schema)) {
        .match => try buf.appendSlice(allocator, "true"),
        .mismatch, .unpublished => try buf.appendSlice(allocator, "false"),
    }

    try buf.append(allocator, '}');
}

/// 采样模式标注：由 main 在每轮 dispatch 前设置。
/// 旧实现硬编码 "instant"，--watch 下仍报 instant，使下游无法区分快照与周期采样。
var sample_mode_label: []const u8 = "instant";

pub fn setSampleMode(mode: []const u8) void {
    sample_mode_label = mode;
}

pub fn sampleMode() []const u8 {
    return sample_mode_label;
}

/// 输出统一的 JSON 信封: {"schema":"zlstack.cli/v1","command":"...","instance":{...},"ts_ms":...,"data":{...}}
pub fn printJsonEnvelope(command: []const u8, data_json: []const u8) void {
    const allocator = std.heap.page_allocator;
    const trimmed = std.mem.trim(u8, data_json, " \r\n");
    // 信封是 CLI 对外的机器可读契约，任何调用方失守都不能让整行输出变成非法 JSON：
    // data 段同样要校验（daemon 直通型视图最容易把文本当成结构体递进来）。
    const final_data = if (isEmbeddableJson(trimmed)) trimmed else if (trimmed.len == 0) "{}" else "{\"error\":\"invalid_data_payload\"}";
    const ts_ms = currentMilliTimestamp();

    // 半截 JSON 比没有 JSON 更坏：消费方会把非法输出读成「字段缺失」而不是「采集失败」。
    // 任何一步分配失败都整封回落到编译期字面量（不再申请内存），保证行永远合法。
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    buildEnvelope(allocator, &buf, command, final_data, ts_ms) catch {
        out.err("错误: JSON 信封组装失败（内存不足），已输出降级信封\n", .{});
        out.print("{s}\n", .{ALLOC_FAILED_ENVELOPE});
        return;
    };

    if (pretty_json_enabled) {
        if (prettyPrintJson(allocator, buf.items)) |pretty| {
            defer allocator.free(pretty);
            out.print("{s}\n", .{pretty});
        } else |_| {
            out.print("{s}\n", .{buf.items});
        }
    } else {
        out.print("{s}\n", .{buf.items});
    }
}

/// 组装失败时的整封降级信封：纯字面量，不触碰 allocator。
const ALLOC_FAILED_ENVELOPE = "{\"schema\":\"zlstack.cli/v1\",\"command\":\"internal\",\"sample_mode\":\"snapshot\",\"truncated\":true,\"instance\":null,\"ts_ms\":0,\"data\":{\"error\":\"alloc_failed\"}}";

fn buildEnvelope(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), command: []const u8, final_data: []const u8, ts_ms: i64) !void {
    try buf.print(allocator, "{{\"schema\":\"zlstack.cli/v1\",\"command\":\"{s}\",\"sample_mode\":\"{s}\",\"truncated\":{s},\"instance\":", .{ command, sample_mode_label, if (query_transport.queryTruncated() > 0) "true" else "false" });
    try appendInstanceJson(buf, allocator);
    try buf.print(allocator, ",\"ts_ms\":{d},\"data\":{s}}}", .{ ts_ms, final_data });
}
