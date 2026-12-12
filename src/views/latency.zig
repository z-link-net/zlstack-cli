//! 延迟分析视图：全链路延迟分布、P50/P90/P99 分位。
//!
//! 数据源口径（逐字核对 zlstack src/observability 的真实导出）：
//!   1. `show prometheus` —— 分位数的**唯一**导出通道：writePrometheusText 里的
//!      zlstack_latency_{count,avg_us,p50_us,p90_us,p99_us,p999_us,max_us}{stage="..."}；
//!   2. `show stage-json` —— 平铺累计计数器（`{"schema_version":..,"view":"stage","poll_calls":..}`），
//!      从不包含 p50/p99；本视图只用它区分「直方图未启用」与「确实没有流量」；
//!   3. 离线文件（--latency-file / ZLSTACK_LATENCY_FILE）—— UDS 取不到分位数时的兜底。
//!
//! 曾经的错误口径：把 stage-json 当成 `{"handler":{"count":..,"p50":..}}` 解析。那份形态
//! daemon 从不输出，于是对着真 daemon 是一张零行空表（mock 用同一份伪造形态自证清白，
//! 门禁全绿）。改走 Prometheus 导出后，表里每一列都有真实出处。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const client = @import("../client.zig");
const common = @import("common.zig");
const latency_hist = @import("latency_hist.zig");
const latency_table = @import("latency_table.zig");
const jsonNum = common.jsonF64OrNull;
const printHistHeader = latency_table.printHistHeader;
const printHistRow = latency_table.printHistRow;
const printOfflineTable = latency_table.printOfflineTable;
pub const HistStage = latency_hist.HistStage;
pub const HIST_STAGES = latency_hist.HIST_STAGES;
pub const HistRow = latency_hist.HistRow;
pub const Histogram = latency_hist.Histogram;
pub const collectHistogram = latency_hist.collectHistogram;
const promMetricValue = latency_hist.promMetricValue;

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const readFileAlloc = common.readFileAlloc;
const extractJsonInt = common.extractJsonInt;
const extractJsonFloat = common.extractJsonFloat;
const extractJsonIntOpt = common.extractJsonIntOpt;
const printJsonUnreachable = common.printJsonUnreachable;

const DEFAULT_LATENCY_FILE = "/tmp/zlstack_latency.json"; // allow-hardcoded: 兜底默认路径，可经 --latency-file/ZLSTACK_LATENCY_FILE 覆盖

/// 解析延迟采样文件路径：优先 --latency-file 参数，其次环境变量，最后默认值。
pub fn resolveLatencyFile(cli_arg: ?[]const u8) []const u8 {
    if (cli_arg) |p| return p;
    if (std.c.getenv("ZLSTACK_LATENCY_FILE")) |p| {
        const span = std.mem.span(p);
        if (span.len > 0) return span;
    }
    return DEFAULT_LATENCY_FILE;
}

// ============================================================================
// 1. Prometheus 直方图导出（分位数的权威来源）

/// 分位数不可得时给出**可行动**的成因，而不是留一张空表让人猜。
/// code 是机读口径（与 JSON 信封的 reason 同一套词汇表：不拿中文句子当枚举值），
/// detail 是人读说明；依据只来自已拿到的文本，不做无依据的猜测。
pub const HistogramMissingReason = struct { code: []const u8, detail: []const u8 };

/// `show prometheus` 这一次查询的归因快照。
///
/// 为什么不能直接用全局健康度/最后 errno：入口的实例身份探测（show info / version）
/// 已经往同一份计数里写过，后面的 `show stage-json` 也会覆盖 session 里那一格 errno。
/// 拿差值才能把成因归到 prometheus 本次查询上。
pub const PromProbe = struct {
    errno: std.os.linux.E = .SUCCESS,
    not_ready: usize = 0,
    unknown_cmd: usize = 0,

    fn reason(self: PromProbe) common.UnreachableReason {
        return common.classifyUnreachable(.{ .not_ready = self.not_ready, .unknown_cmd = self.unknown_cmd }, self.errno);
    }
};

/// 查询前后各取一次健康度，返回本次查询引入的增量计数（单调递增，倒挂时按 0 算）。
pub fn makePromProbe(before: common.QueryHealth, after: common.QueryHealth, errno: std.os.linux.E) PromProbe {
    return .{
        .errno = errno,
        .not_ready = if (after.not_ready > before.not_ready) after.not_ready - before.not_ready else 0,
        .unknown_cmd = if (after.unknown_cmd > before.unknown_cmd) after.unknown_cmd - before.unknown_cmd else 0,
    };
}

/// 「问不到」必须交代为什么问不到：路径不存在、权限不足、socket 文件残留但监听者已退
/// （发压机/测试套件重跑后最常见）、命令不被承认——处置方向完全不同，笼统一句「不可达」
/// 会把人推向「重启 daemon」。分类与 `-j` 信封的 `reason` 共用 `common.classifyUnreachable`。
fn unreachableDetail(dst: []u8, probe: PromProbe) []const u8 {
    return probe.reason().text(dst, probe.errno, "show prometheus");
}

fn histogramMissingReason(prom: ?[]const u8, stage_json: ?[]const u8, dst: []u8, probe: PromProbe) HistogramMissingReason {
    const p = prom orelse return .{
        .code = "source_unreachable",
        .detail = unreachableDetail(dst, probe),
    };
    if (std.mem.indexOf(u8, p, "zlstack_runtime_initialized 0") != null) return .{
        .code = "daemon_runtime_not_initialized",
        .detail = "daemon runtime 未初始化：zlstackd 已起但第一个 App 尚未注册",
    };
    if (std.mem.indexOf(u8, p, "zlstack_latency_count 0") != null) return .{
        .code = "latency_histogram_disabled",
        .detail = "延迟直方图未启用：daemon 侧 trace SHM 未初始化，分位数不会被聚合",
    };
    if (stage_json) |s| {
        const calls = format.parseKvIntOpt(s, "app_handler_calls") orelse 0;
        if (calls > 0) return .{
            .code = "no_latency_metrics",
            .detail = "分位数导出里没有带标签的 latency 指标（daemon 版本可能早于该导出）",
        };
    }
    return .{
        .code = "no_latency_samples",
        .detail = "分位数导出里没有带标签的 latency 指标：可能是服务尚未产生请求，或 daemon 未含该导出",
    };
}

// ============================================================================
// 2. 微秒级延时详细直方图 (latency)
// ============================================================================
pub fn renderLatency(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool, latency_file: ?[]const u8) !void {
    // 分位数只来自 Prometheus 导出；stage-json 仅作成因判据（它从不含分位数）
    const health_before = common.queryHealth();
    const prom: ?[]u8 = queryUds(allocator, sock_path, "show prometheus");
    // 归因快照要立刻取：下一条 queryUds 会覆盖 session 里的 errno，也会往全局计数里再叠一笔
    const prom_errno: std.os.linux.E = if (prom == null) client.lastErrno() else .SUCCESS;
    const prom_probe = makePromProbe(health_before, common.queryHealth(), prom_errno);
    defer if (prom) |c| allocator.free(c);
    const stage_json: ?[]u8 = queryUds(allocator, sock_path, "show stage-json");
    defer if (stage_json) |c| allocator.free(c);

    const latency_path = resolveLatencyFile(latency_file);
    const hist = collectHistogram(prom orelse "");

    // 拿不到分位数才读离线文件（避免实时遥测与离线样本混在同一张表里）
    var file_content: ?[]u8 = null;
    if (hist.sampled == 0) {
        file_content = readFileAlloc(allocator, latency_path, 32768);
    }
    defer if (file_content) |c| allocator.free(c);

    if (is_json) {
        renderLatencyJson(allocator, sock_path, hist, prom, stage_json, file_content, latency_path, prom_probe);
        return;
    }

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[全链路微秒时延分布画像] Microsecond End-to-End Latency Histogram{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (hist.sampled > 0) {
        out.print("  {s}数据来源: 实时 UDS（show prometheus 的 zlstack_latency_*{{stage=..}} 直方图导出）{s}\n\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
        printHistHeader();
        for (hist.rows) |row| {
            if (!row.hasSamples()) continue;
            printHistRow(row);
        }
        // daemon 不导出零计数阶段：显式说明「未列出」的含义，免得被读成「那些阶段不存在」
        out.print("  {s}未列出的阶段 = 该阶段零样本（daemon 只导出 count>0 的阶段）{s}\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
        return;
    }

    // 没有分位数：先说清成因，再看离线文件能否兜住
    var rbuf: [256]u8 = undefined;
    const missing = histogramMissingReason(prom, stage_json, &rbuf, prom_probe);
    out.print("  {s}分位数不可得: {s}{s}\n\n", .{ format.ansi(.yellow), missing.detail, format.ansi(.reset) });

    if (file_content) |content| {
        out.print("  {s}数据来源: 离线文件 {s}（非实时遥测，结论强度更低）{s}\n\n", .{
            format.ansi(.dim), latency_path, format.ansi(.reset),
        });
        printOfflineTable(content);
        return;
    }
    if (prom == null and stage_json == null) {
        out.print("  daemon 不可达（{s}），既无实时分位数也无离线快照\n", .{sock_path});
        return;
    }
    out.print("  离线文件 {s} 不存在：本节没有任何时延读数（不是「时延为 0」）\n", .{latency_path});
}

/// 在已有 JSON 对象文本的**最前面**插入 `data_source` 键。
/// 只在内容确实是 `{...}` 时改写，否则原样复制，避免造出非法 JSON。
/// 离线快照前置数据来源标记；`missing` 是实时直方图不可得的成因（仅在直方图为空时走这条路）。
fn renderLatencyJson(
    allocator: std.mem.Allocator,
    sock_path: []const u8,
    hist: Histogram,
    prom: ?[]const u8,
    stage_json: ?[]const u8,
    file_content: ?[]const u8,
    latency_path: []const u8,
    prom_probe: PromProbe,
) void {
    if (hist.sampled == 0) {
        if (file_content) |content| {
            // 离线快照沿用原口径：整份 JSON 前置一个 data_source 标记；但必须同时带上
            // 「实时直方图为何不可得」的成因码——daemon 会把这个文件写成一组 count=0，
            // 只给快照不给成因，消费方就分不清「没流量」与「直方图未启用/runtime 未就绪」。
            var rbuf_a: [256]u8 = undefined;
            const missing = histogramMissingReason(prom, stage_json, &rbuf_a, prom_probe);
            const js = withDataSource(allocator, content, "file:offline", missing) catch {
                printJsonEnvelope("latency", "{\"error\":\"alloc_failed\"}");
                return;
            };
            defer allocator.free(js);
            printJsonEnvelope("latency", js);
            return;
        }
        if (prom == null and stage_json == null) {
            // 双源皆空 = 采集失败，不是「还没采样」：旧实现写 no_samples_yet，
            // 脚本侧会把「daemon 已死」读成「服务空闲」。
            printJsonUnreachable("latency", sock_path);
            return;
        }
    }

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);

    // 同一行里 6 个数字各自独占缓冲（渲染别名规则，见 scripts/check_render_alias.py）
    var nb: [6][32]u8 = undefined;
    var esc: [512]u8 = undefined;
    const source: []const u8 = if (hist.sampled > 0) "uds:show_prometheus" else if (file_content != null) "file:offline" else "none";
    data.print(allocator, "{{\"data_source\":\"{s}\",\"histogram_available\":{},\"stages\":[", .{ source, hist.sampled > 0 }) catch return;
    var first = true;
    for (hist.rows) |row| {
        if (!row.hasSamples()) continue;
        if (!first) data.append(allocator, ',') catch return;
        first = false;
        data.print(allocator, "{{\"stage\":\"{s}\",\"count\":{d},\"avg_us\":{s},\"p50_us\":{s},\"p90_us\":{s},\"p99_us\":{s},\"p999_us\":{s},\"max_us\":{s}}}", .{
            row.stage,
            row.count orelse 0,
            jsonNum(&nb[0], row.avg),
            jsonNum(&nb[1], row.p50),
            jsonNum(&nb[2], row.p90),
            jsonNum(&nb[3], row.p99),
            jsonNum(&nb[4], row.p999),
            jsonNum(&nb[5], row.max),
        }) catch return;
    }
    data.appendSlice(allocator, "]") catch return;
    if (hist.sampled == 0) {
        var rbuf_b: [256]u8 = undefined;
        const missing = histogramMissingReason(prom, stage_json, &rbuf_b, prom_probe);
        data.print(allocator, ",\"reason\":\"{s}\",\"reason_detail\":\"{s}\"", .{
            missing.code,
            common.jsonEscapeInto(&esc, missing.detail),
        }) catch return;
    }
    // 累计计数器原样带上（它本身就是合法 JSON 对象），供交叉核对
    if (stage_json) |s| {
        const trimmed = std.mem.trim(u8, s, " \r\n\t");
        if (trimmed.len > 1 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') {
            data.print(allocator, ",\"stage_counters\":{s}", .{trimmed}) catch return;
        }
    }
    if (hist.sampled == 0 and file_content != null) {
        data.print(allocator, ",\"offline_file\":\"{s}\"", .{latency_path}) catch return;
    }
    data.appendSlice(allocator, "}") catch return;
    printJsonEnvelope("latency", data.items);
}

fn withDataSource(allocator: std.mem.Allocator, content: []const u8, source: []const u8, missing: HistogramMissingReason) ![]const u8 {
    const trimmed = std.mem.trim(u8, content, " \r\n");
    if (trimmed.len < 2 or trimmed[0] != '{') return allocator.dupe(u8, trimmed);
    var esc: [512]u8 = undefined;
    return std.fmt.allocPrint(
        allocator,
        "{{\"data_source\":\"{s}\",\"realtime_reason\":\"{s}\",\"realtime_reason_detail\":\"{s}\",{s}",
        .{ source, missing.code, common.jsonEscapeInto(&esc, missing.detail), trimmed[1..] },
    );
}

test "latency: json field extraction" {
    const testing = std.testing;
    const json_sample =
        \\{"handler":{"count":5000,"avg":8.4,"p50":7.2,"p90":11.5,"p99":22.1,"p999":45.0,"max":120.0}}
    ;
    try testing.expectEqual(@as(u64, 5000), extractJsonInt(json_sample, "count"));
    try testing.expectApproxEqAbs(@as(f64, 8.4), extractJsonFloat(json_sample, "avg"), 0.001);
    try testing.expectApproxEqAbs(@as(f64, 22.1), extractJsonFloat(json_sample, "p99"), 0.001);
}

test "latency: 直方图取自 daemon 真实导出的 Prometheus 指标名" {
    const testing = std.testing;
    // 指标名逐字抄自 zlstack src/observability/mgmt_writer.zig 的 writePrometheusText
    // （zlstack_latency_count/avg_us/p50_us/p90_us/p99_us/p999_us/max_us + stage 标签）。
    // 这四个名字任何一个漂了，本用例红；不留到运行时才发现「表里全是 n/a」。
    const prom =
        \\# TYPE zlstack_latency_count counter
        \\zlstack_latency_count 0
        \\zlstack_latency_count{stage="handler"} 5000
        \\zlstack_latency_avg_us{stage="handler"} 8.4
        \\zlstack_latency_p50_us{stage="handler"} 7.2
        \\zlstack_latency_p90_us{stage="handler"} 11.5
        \\zlstack_latency_p99_us{stage="handler"} 22.1
        \\zlstack_latency_p999_us{stage="handler"} 45.0
        \\zlstack_latency_max_us{stage="handler"} 120.0
        \\zlstack_latency_count{stage="parse"} 12
    ;
    const h = collectHistogram(prom);
    const handler = h.get("handler").?;
    try testing.expectEqual(@as(u64, 5000), handler.count.?);
    try testing.expectApproxEqAbs(@as(f64, 8.4), handler.avg.?, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 22.1), handler.p99.?, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 45.0), handler.p999.?, 0.001);
    // parse 只有 count 行：其余分位数必须保持 null（渲染 n/a），不能补 0
    const parse = h.get("parse").?;
    try testing.expectEqual(@as(u64, 12), parse.count.?);
    try testing.expectEqual(@as(?f64, null), parse.p50);
    try testing.expectEqual(@as(usize, 2), h.labeled);
    try testing.expectEqual(@as(usize, 2), h.sampled);
    // 无标签的 `zlstack_latency_count 0` 不得被当成某个阶段的读数
    try testing.expectEqual(@as(?[]const u8, null), promMetricValue(prom, "zlstack_latency_count", "accept"));
}

test "latency: SHM 未初始化占位行被判成「直方图未启用」而不是零延迟" {
    const testing = std.testing;
    const prom =
        \\# TYPE zlstack_latency_count counter
        \\zlstack_latency_count 0
    ;
    const h = collectHistogram(prom);
    try testing.expectEqual(@as(usize, 0), h.labeled);
    try testing.expectEqual(@as(usize, 0), h.sampled);
    var rbuf: [256]u8 = undefined;
    const reason = histogramMissingReason(prom, null, &rbuf, .{});
    try testing.expectEqualStrings("latency_histogram_disabled", reason.code);
    try testing.expect(std.mem.indexOf(u8, reason.detail, "trace SHM") != null);
}

test "latency: 离线快照必须同时交出「实时直方图为何不可得」的成因码" {
    const testing = std.testing;
    const allocator = testing.allocator;
    // 真 daemon 会把 /tmp/zlstack_latency.json 写成一组 count=0（trace.zig writeLatencyJson）。
    // 只递快照不递成因，消费方读到一表 0 就分不清「没流量」与「直方图未启用」。
    const offline = "{\"latency_us\": {\"handler\": {\"count\": 0, \"p50\": 0.0}}}";
    var rbuf: [256]u8 = undefined;
    const missing = histogramMissingReason(null, null, &rbuf, .{ .errno = .CONNREFUSED }); // 双源皆空 = 采集失败
    // 成因码不能停在「不可达」：ECONNREFUSED 的现场含义是 socket 文件在、监听者不在
    // （测试套件重跑后留的孤儿文件最常见），与「daemon 根本没起」的处置完全不同。
    try testing.expect(std.mem.indexOf(u8, missing.detail, "连接被拒绝") != null);
    try testing.expect(std.mem.indexOf(u8, missing.detail, "errno=") != null);
    const js = try withDataSource(allocator, offline, "file:offline", missing);
    defer allocator.free(js);
    // 插进去的那一串必须是合法 JSON 键值对，不能拼出 `{"data_source":...,"latency_us"` 这种断句
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, js, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("file:offline", parsed.value.object.get("data_source").?.string);
    try testing.expectEqualStrings("source_unreachable", parsed.value.object.get("realtime_reason").?.string);
    try testing.expect(parsed.value.object.get("latency_us") != null);

    // 非对象内容（截断/空响应）原样返回，不被改写成非法 JSON
    const raw = try withDataSource(allocator, "not json", "file:offline", missing);
    defer allocator.free(raw);
    try testing.expectEqualStrings("not json", raw);
}

test "latency: 问不到的成因来自分类，不允许退化成「无错误（errno=0）」" {
    const testing = std.testing;
    // 旧 daemon 不实现 show prometheus：queryUds 回 null 而 errno 仍是 .SUCCESS。
    // 只按 errno 归因会印出「问不到：无错误（errno=0）」——自相矛盾且不可行动。
    var rbuf_u: [256]u8 = undefined;
    const unknown = histogramMissingReason(null, null, &rbuf_u, .{ .unknown_cmd = 1 });
    try testing.expectEqualStrings("source_unreachable", unknown.code);
    try testing.expect(std.mem.indexOf(u8, unknown.detail, "daemon 不承认这条命令") != null);
    try testing.expect(std.mem.indexOf(u8, unknown.detail, "errno=0") == null);

    // daemon 可达但 runtime 未初始化：优先级高于 errno（此时重启 daemon 是错的处置）
    var rbuf_n: [256]u8 = undefined;
    const not_ready = histogramMissingReason(null, null, &rbuf_n, .{ .not_ready = 1, .errno = .CONNREFUSED });
    try testing.expect(std.mem.indexOf(u8, not_ready.detail, "runtime 未初始化") != null);

    // 差值口径：入口的身份探测也会累加全局计数，不能被算到 prometheus 这一次查询头上
    const probe = makePromProbe(.{ .not_ready = 3, .unknown_cmd = 1 }, .{ .not_ready = 3, .unknown_cmd = 2 }, .SUCCESS);
    try testing.expectEqual(@as(usize, 0), probe.not_ready);
    try testing.expectEqual(@as(usize, 1), probe.unknown_cmd);
    try testing.expectEqualStrings("unknown_command", probe.reason().code());
}
