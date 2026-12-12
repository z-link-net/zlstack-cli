//! 延迟表格渲染：Prometheus 表与离线快照表。
//!
//! 从 views/latency.zig 拆出（渲染职责）。缺失值打印 n/a / "-"，绝不写成 0。

const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");
const HistRow = @import("latency_hist.zig").HistRow;
const extractJsonIntOpt = common.extractJsonIntOpt;
const extractJsonFloat = common.extractJsonFloat;

pub fn printHistHeader() void {
    out.print("  {s:<18} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}{s}\n", .{
        "PIPELINE STAGE", "SAMPLES", "AVG", "P50", "P90", "P99", "P99.9", "MAX", format.ansi(.bold),
    });
    out.print("  {s}\n", .{"=" ** 96});
}

/// 单个分位数读数：null → n/a（未下发），实测 0 才写 0.0 us
fn usOrNa(dst: []u8, v: ?f64) []const u8 {
    const x = v orelse return "n/a";
    return format.formatUs(dst, x);
}

pub fn printHistRow(row: HistRow) void {
    var b_cnt: [32]u8 = undefined;
    var b_avg: [32]u8 = undefined;
    var b_p50: [32]u8 = undefined;
    var b_p90: [32]u8 = undefined;
    var b_p99: [32]u8 = undefined;
    var b_p999: [32]u8 = undefined;
    var b_max: [32]u8 = undefined;

    const cnt_s = if (row.count) |c| format.formatCount(&b_cnt, c) else "n/a";
    // 第一列用 daemon 的 ASCII 阶段名（对齐靠字节宽度就准确），中文说明放在行尾
    // 不参与对齐——否则 `{s:<24}` 会按字节补齐，CJK 行比 ASCII 行短两格。
    out.print("  {s:<18} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}", .{
        row.stage,
        cnt_s,
        usOrNa(&b_avg, row.avg),
        usOrNa(&b_p50, row.p50),
        usOrNa(&b_p90, row.p90),
        usOrNa(&b_p99, row.p99),
        usOrNa(&b_p999, row.p999),
        usOrNa(&b_max, row.max),
    });
    out.print("  {s}{s}{s}\n", .{ format.ansi(.dim), row.label, format.ansi(.reset) });
}

/// JSON 分支：分位数可用时给出结构化逐阶段表；否则给出显式成因。
/// 绝不把 Prometheus 纯文本原样塞进 data（那会让下游 JSON 解析整条失败）。
/// 离线快照表（CLI 自有文件形态：`{"handler":{"count":..,"p50":..}}`）
pub fn printOfflineTable(content: []const u8) void {
    out.print("  {s:<20} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}{s}\n", .{
        "PIPELINE STAGE", "SAMPLES", "AVG", "P50", "P90", "P99", "P99.9", "MAX", format.ansi(.bold),
    });
    out.print("  {s}\n", .{"=" ** 90});

    const stages = [_]struct { []const u8, []const u8 }{
        .{ "handler", "HTTP Business Handler" },
        .{ "tx_send", "TX Packet Send & DMA" },
        .{ "accept", "TCP Handshake / Accept" },
        .{ "parse", "HTTP Request Parse" },
        .{ "route", "Session Route Lookup" },
        .{ "response", "HTTP Response Builder" },
        .{ "complete", "TX Completion Reclaim" },
    };

    for (stages) |st| {
        renderFullLatencyLine(content, st[0], st[1]);
    }
}

pub fn renderFullLatencyLine(json_text: []const u8, key: []const u8, name: []const u8) void {
    var search_buf: [64]u8 = undefined;
    if (key.len + 3 > search_buf.len) return;
    const search = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return;

    const pos = std.mem.indexOf(u8, json_text, search) orelse return;
    const sub = json_text[pos + search.len ..];
    const brace_end = std.mem.indexOfScalar(u8, sub, '}') orelse return;
    const item = sub[0..brace_end];

    const cnt = extractJsonIntOpt(item, "count");
    // count 字段缺失 = 该阶段没有遥测（跳过合理）；测得 0 = 阶段存在但零样本，必须显式呈现，
    // 否则「阶段存在但零样本」与「阶段不存在」在输出上无法区分。
    const samples = cnt orelse return;

    // 零样本阶段的分位数无意义：打印占位符而不是 0.0us（那会被读成「极快」）
    if (samples == 0) {
        out.print("  {s:<20} {d:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}\n", .{
            name, samples, "-", "-", "-", "-", "-", "-",
        });
        return;
    }
    const avg = extractJsonFloat(item, "avg");
    const p50 = extractJsonFloat(item, "p50");
    const p90 = extractJsonFloat(item, "p90");
    const p99 = extractJsonFloat(item, "p99");
    const p999 = extractJsonFloat(item, "p999");
    const max = extractJsonFloat(item, "max");

    var b_cnt: [32]u8 = undefined;
    var b_avg: [32]u8 = undefined;
    var b_p50: [32]u8 = undefined;
    var b_p90: [32]u8 = undefined;
    var b_p99: [32]u8 = undefined;
    var b_p999: [32]u8 = undefined;
    var b_max: [32]u8 = undefined;

    out.print("  {s:<20} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10} {s:<10}\n", .{
        name,
        format.formatCount(&b_cnt, samples),
        format.formatUs(&b_avg, avg),
        format.formatUs(&b_p50, p50),
        format.formatUs(&b_p90, p90),
        format.formatUs(&b_p99, p99),
        format.formatUs(&b_p999, p999),
        format.formatUs(&b_max, max),
    });
}
