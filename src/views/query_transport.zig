//! UDS 查询传输层：连接、缓存、健康度与「问不到」成因分类。
//!
//! 从 views/common.zig 拆出（可维护性重构）。视图模块经 common 重导出继续使用同一 API。

const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const Client = @import("../client.zig").Client;
const text = @import("common_text.zig");
const isEmbeddableJson = text.isEmbeddableJson;

pub const QueryHealth = struct {
    ok: usize = 0,
    failed: usize = 0,
    /// 响应被 4MiB 上限/总预算截断的次数：数据不完整，属降级（退出码 3）。
    truncated: usize = 0,
    /// 「daemon 可达但该命令回空响应」的次数：子命令未实现或运行时未就绪。
    /// 单独计数是为了让收尾文案区分「实例挂了」与「这条命令在这个版本上还没有」。
    empty: usize = 0,
    /// daemon 回「runtime not initialized」横幅的次数：进程活着，但还没有任何 App
    /// 注册，`show` 的多数视图在这个窗口里没有数据可读。
    not_ready: usize = 0,
    /// daemon 明确回「不认识这条命令」的次数（旧版本 daemon 常见）。
    unknown_cmd: usize = 0,
    /// daemon 可达但 JSON 响应结构损坏；区别于连不上和响应截断。
    invalid_json: usize = 0,
};

/// daemon 一次回复的定性。纯函数，便于单测。
///
/// 为什么需要它：真实 daemon 在这两种情况下回的都是**非空文本**——
///   1. 第一个 App 注册前，所有非 runtime-free 的 `show` 子命令回
///      `runtime not initialized; waiting for first App registration`
///      （zlstack `src/observability/mgmt_server.zig` 的 isRuntimeFreeSubcommand 分支）；
///   2. 命令不被该版本支持时回 `Unknown command: <cmd>`。
/// 把这两类横幅当遥测喂给解析器，结果是「所有键都取不到 → 全部渲染 0 → 退出码 0」，
/// 也就是把「还没数据」伪装成「数据全为 0 的健康实例」——正是本仓最贵的静默失真。
pub const DaemonReplyKind = enum {
    /// 正常的 kv / 表格 / JSON 遥测数据
    telemetry,
    /// daemon 活着但 runtime 未初始化（等待第一个 App 注册）
    runtime_not_ready,
    /// daemon 不认识这条命令
    unknown_command,
};

/// runtime 未就绪横幅前缀（与 zlstack mgmt_server 下发文本逐字对齐）。
const NOT_READY_PREFIX = "runtime not initialized";
/// 未知命令回复前缀。
const UNKNOWN_CMD_PREFIX = "Unknown command";

pub fn classifyDaemonReply(resp: []const u8) DaemonReplyKind {
    const s = std.mem.trim(u8, resp, " \t\r\n");
    if (std.mem.startsWith(u8, s, NOT_READY_PREFIX)) return .runtime_not_ready;
    if (std.mem.startsWith(u8, s, UNKNOWN_CMD_PREFIX)) return .unknown_command;
    return .telemetry;
}

var g_health: QueryHealth = .{};

pub fn queryHealth() QueryHealth {
    return g_health;
}

pub fn resetQueryHealth() void {
    g_health = .{};
    consecutive_timeouts = 0;
}

/// 连续超时计数：daemon 已确认无响应时，后续查询不再逐个付满超时。
/// 12 个查询×2s = 24s 挂起对运维不可接受；阈值取 2，避免单个重命令偶发超时
/// （如 show all-json）误屏蔽后续正常查询。
var consecutive_timeouts: u8 = 0;

fn recordOk() void {
    g_health.ok += 1;
    consecutive_timeouts = 0;
}

fn recordFail() void {
    g_health.failed += 1;
}

fn recordTruncated() void {
    g_health.truncated += 1;
}

/// 空响应：既计入 failed（驱动退出码 3），也单独计入 empty（供文案定性）。
fn recordEmpty() void {
    g_health.empty += 1;
    g_health.failed += 1;
}

/// 状态横幅（未就绪 / 未知命令）也计入 failed：它不是数据，视图必须走降级支。
fn recordNotReady() void {
    g_health.not_ready += 1;
    g_health.failed += 1;
}

fn recordUnknownCmd() void {
    g_health.unknown_cmd += 1;
    g_health.failed += 1;
}

fn recordInvalidJson() void {
    g_health.invalid_json += 1;
    g_health.failed += 1;
}

/// 本轮是否「一个成功查询都没有、且确实尝试过并失败」：`--watch` 用它决定是否
/// 作废 socket 路径缓存并重新探测（daemon 重启后可能换了 sock 路径）。
/// 只看 failed>0 不够：全缓存命中的轮次没有新失败，但也说明不了可达性。
pub fn queryRoundAllFailed() bool {
    const h = g_health;
    return h.ok == 0 and (h.failed > 0 or h.truncated > 0);
}

/// 本次调用内出现过多少次「可达但空响应」（收尾提示用）。
pub fn queryEmptyCount() usize {
    return g_health.empty;
}

/// 本次调用内有多少次查询撞上「daemon 活着但 runtime 未初始化」。
pub fn queryNotReadyCount() usize {
    return g_health.not_ready;
}

/// 本次调用内有多少次查询被 daemon 判为不支持的命令（旧版本常见）。
pub fn queryUnknownCmdCount() usize {
    return g_health.unknown_cmd;
}

/// 本命令内是否出现过被截断的响应（视图/信封据此标注）。
pub fn queryTruncated() usize {
    return g_health.truncated;
}

/// doctor 自检的 FAIL 必须并入健康度：否则「daemon 可达但自检项失败」会退化成
/// rc=0，cron/CI 无法用退出码门禁。warn 不改退出码（能力降级，非错误）。
pub fn recordDoctorFails(n: usize) void {
    if (n == 0) return;
    g_health.failed += n;
}

pub fn recordViewFailure() void {
    recordFail();
}

/// 单次 CLI 调用内的查询缓存：相同命令只建立一次 UDS 连接。
/// 缓存命中时返回 dup 副本，保持“调用方负责 free”的既有契约。
const cache_capacity = 24;
const CacheEntry = struct { cmd: []u8 = &.{}, resp: []u8 = &.{} };
var cache_entries: [cache_capacity]CacheEntry = .{CacheEntry{}} ** cache_capacity;
var cache_len: usize = 0;
var cache_enabled: bool = false;
var cache_allocator: ?std.mem.Allocator = null;

pub fn enableQueryCache() void {
    cache_enabled = true;
}

/// 清空缓存（--watch 每轮必须清空，否则刷新的是陈数据）。
pub fn resetQueryCache() void {
    if (cache_allocator) |allocator| {
        for (cache_entries[0..cache_len]) |entry| {
            allocator.free(entry.cmd);
            allocator.free(entry.resp);
        }
        cache_allocator = null;
    }
    cache_len = 0;
}

fn cacheLookup(cmd: []const u8) ?[]const u8 {
    if (!cache_enabled) return null;
    for (cache_entries[0..cache_len]) |entry| {
        if (std.mem.eql(u8, entry.cmd, cmd)) return entry.resp;
    }
    return null;
}

fn cacheStore(allocator: std.mem.Allocator, cmd: []const u8, resp: []const u8) void {
    if (!cache_enabled or cache_len >= cache_capacity) return;
    const key = allocator.dupe(u8, cmd) catch return;
    const val = allocator.dupe(u8, resp) catch {
        allocator.free(key);
        return;
    };
    cache_allocator = allocator;
    cache_entries[cache_len] = .{ .cmd = key, .resp = val };
    cache_len += 1;
}

/// 通过 UDS 发送查询命令并返回文本响应。失败时返回 null（同时记入健康度）。
pub fn queryUds(allocator: std.mem.Allocator, sock_path: []const u8, cmd: []const u8) ?[]u8 {
    if (cacheLookup(cmd)) |cached| {
        recordOk();
        return allocator.dupe(u8, cached) catch null;
    }
    if (consecutive_timeouts >= 2) {
        // fail-closed：短路也要记健（而不是谎报空数据），仅避免重复等待
        recordFail();
        return null;
    }
    var client = Client.connect(allocator, sock_path) catch {
        recordFail();
        return null;
    };
    defer client.deinit();
    const resp = client.sendCommand(cmd) catch |err| {
        recordFail();
        if (err == error.TimedOut) consecutive_timeouts += 1 else consecutive_timeouts = 0;
        return null;
    };
    const truncated = @import("../client.zig").lastResponseTruncated();
    if (truncated) recordTruncated();
    if (truncated and std.mem.endsWith(u8, cmd, "-json")) {
        allocator.free(resp);
        return null;
    }
    if (std.mem.trim(u8, resp, " \r\n").len == 0) {
        // 空响应 = daemon 不认识该子命令，或运行时尚未就绪。它**不是**「有数据但都是 0」：
        // 旧实现返回空串，视图照常走完 parseKvInt("") == 0 的路径，把采集失败渲染成健康零值
        // （历史缺陷：diag / cc-stats 因此输出 HEALTHY）。
        allocator.free(resp);
        recordEmpty();
        return null;
    }
    // 非空但只是状态横幅（runtime 未就绪 / 命令不支持）：同样不能当数据。
    // 旧实现只拦空串，横幅照旧进入解析器：zlstackd 刚起、App 还没注册的那几十秒里，
    // `drop` 会打一屏全 0 归因树并返回 0，`top` 会打全 0 看板——伪健康比崩溃贵。
    // 也不写进缓存：未就绪是瞬时状态，下一轮必须重新问。
    switch (classifyDaemonReply(resp)) {
        .telemetry => {},
        .runtime_not_ready => {
            allocator.free(resp);
            recordNotReady();
            return null;
        },
        .unknown_command => {
            allocator.free(resp);
            recordUnknownCmd();
            return null;
        },
    }
    if (std.mem.endsWith(u8, cmd, "-json") and !isEmbeddableJson(resp)) {
        allocator.free(resp);
        recordInvalidJson();
        return null;
    }
    recordOk();
    if (!truncated) cacheStore(allocator, cmd, resp);
    return resp;
}

/// P0#2: 在单个 UDS 连接上依次发送多个命令，返回每个命令的响应切片。
/// 调用方负责 free 每个非 null 元素。
/// P1#6: daemon 协议为“单连接-单命令”（send cmd → read until EOF/shutdown WR → 连接关闭），
/// 因此本函数实际为每个命令创建独立连接。但仍封装为批量接口，避免调用方编写重复循环。
/// 与逐次手动调用 queryUds 相比，本函数减少了调用方的循环代码量和错误处理复杂度。
/// 返回的数组长度等于 cmds.len，失败的命令对应位置为 null。
pub fn queryUdsMulti(allocator: std.mem.Allocator, sock_path: []const u8, cmds: []const []const u8) ?[]?[]u8 {
    const results = allocator.alloc(?[]u8, cmds.len) catch return null;
    // 全部失败时返回 null
    var any_success = false;
    for (cmds, 0..) |cmd, i| {
        results[i] = queryUds(allocator, sock_path, cmd);
        if (results[i] != null) any_success = true;
    }
    if (!any_success) {
        allocator.free(results);
        return null;
    }
    return results;
}

/// fail-closed：数据源不可达时输出显式告警（而非静默渲染为健康零值）。
pub fn warnDaemonUnreachable(context: []const u8, sock_path: []const u8) void {
    const e = @import("../client.zig").lastErrno();
    out.err("  {s}{s}[✗ DATA SOURCE UNAVAILABLE]{s} 无法从 zlstackd 获取 {s} 遥测（套接字: {s}；不可达，或该命令返回空响应）\n", .{
        format.ansi(.red), format.ansi(.bold), format.ansi(.reset), context, sock_path,
    });
    out.err("  {s}  诊断: {s}（errno={d}）——以下数值均不可信{s}\n", .{
        format.ansi(.dim), @import("../client.zig").describeErrno(e), @intFromEnum(e), format.ansi(.reset),
    });
    // 「连不上」与「连上了但还没数据」必须分开说：前者要查 daemon 进程，后者只需等 App 注册。
    const h = g_health;
    if (h.not_ready > 0) {
        out.err("  {s}  成因: daemon 已连接但 runtime 未初始化（{d} 次）——zlstackd 已起、第一个 App 尚未注册；" ++
            "这是「没有数据」而不是「数据为 0」，等应用拉起后重试{s}\n", .{ format.ansi(.yellow), h.not_ready, format.ansi(.reset) });
    }
    if (h.unknown_cmd > 0) {
        out.err("  {s}  成因: daemon 不承认这条命令（{d} 次）——该版本未实现这个子命令，请核对 zlstackd 版本{s}\n", .{
            format.ansi(.yellow), h.unknown_cmd, format.ansi(.reset),
        });
    }
    if (h.invalid_json > 0) {
        out.err("  {s}  成因: daemon 可达但 JSON 响应损坏（{d} 次），请检查 daemon 管理面版本与输出{s}\n", .{
            format.ansi(.yellow), h.invalid_json, format.ansi(.reset),
        });
    }
    out.err("\n", .{});
}

/// 「问不到」的成因分类。优先级固定为 未就绪 > 不承认命令 > 连接层错误 > 空响应。
///
/// 为什么不是只看 errno：daemon 不承认某条命令时连接是**成功**的，errno 停在 .SUCCESS；
/// 此时只报 errno 会写出「问不到：无错误（errno=0）」这种自相矛盾的说明。所以上下文计数
/// （哪些命令被拒/未就绪）必须与 errno 一起参与判定。
///
/// 机读码与人读文案共用同一个入口，避免 `-j` 的 `reason` 与文本降级行互相矛盾。
pub const UnreachableReason = enum {
    io_error,
    runtime_not_initialized,
    unknown_command,
    truncated_response,
    invalid_json_payload,
    empty_response,

    pub fn code(self: UnreachableReason) []const u8 {
        return switch (self) {
            .io_error => "io_error",
            .runtime_not_initialized => "daemon_runtime_not_initialized",
            .unknown_command => "unknown_command",
            .truncated_response => "truncated_response",
            .invalid_json_payload => "invalid_json_payload",
            .empty_response => "empty_response",
        };
    }

    /// 人读成因说明（不给枚举值填中文：机读口径永远走 `code()`）。
    /// `subject` 是问不到的那条命令（如 "show prometheus"）；`dst` 由调用方提供，
    /// 不留悬空指针。容量不够时回落成短句，不抛错（降级行不能把视图卡死）。
    pub fn text(self: UnreachableReason, dst: []u8, e: std.os.linux.E, subject: []const u8) []const u8 {
        const client = @import("../client.zig");
        return switch (self) {
            .io_error => std.fmt.bufPrint(
                dst,
                "{s} 问不到：{s}（errno={d}）",
                .{ subject, client.describeErrno(e), @intFromEnum(e) },
            ) catch "连接层失败：成因文案已超预算",
            .runtime_not_initialized => std.fmt.bufPrint(
                dst,
                "{s} 问不到：daemon 可达但 runtime 未初始化（zlstackd 已起、第一个 App 尚未注册）",
                .{subject},
            ) catch "runtime 未初始化",
            .unknown_command => std.fmt.bufPrint(
                dst,
                "{s} 问不到：daemon 不承认这条命令（该版本未实现，多为 daemon 旧于 CLI）",
                .{subject},
            ) catch "命令不被 daemon 承认",
            .truncated_response => std.fmt.bufPrint(dst, "{s} 问不到：daemon 响应被截断或读超时，数据不完整", .{subject}) catch "响应被截断",
            .invalid_json_payload => std.fmt.bufPrint(dst, "{s} 问不到：daemon 可达但 JSON 响应损坏", .{subject}) catch "JSON 响应损坏",
            .empty_response => std.fmt.bufPrint(
                dst,
                "{s} 问不到：daemon 可达但这条命令回空响应",
                .{subject},
            ) catch "daemon 回空响应",
        };
    }
};

pub fn classifyUnreachable(h: QueryHealth, e: std.os.linux.E) UnreachableReason {
    if (h.not_ready > 0) return .runtime_not_initialized;
    if (h.unknown_cmd > 0) return .unknown_command;
    if (h.truncated > 0) return .truncated_response;
    if (h.invalid_json > 0) return .invalid_json_payload;
    if (e != .SUCCESS) return .io_error;
    return .empty_response;
}

/// fail-closed（JSON 模式）：数据源不可用时输出可机读的错误状态。
/// `status` 保持 daemon_unreachable 以兼容既有消费方；reason/errno 用于区分成因：
/// io_error = 连不上或 IO 失败；daemon_runtime_not_initialized = 进程活着但第一个 App
/// 还没注册（该窗口内绝大多数 show 子命令没有数据）；unknown_command = daemon 不承认该
/// 命令；empty_response = 可达但这条命令回空。
pub fn recordOkForTest() void {
    recordOk();
}
