//! Prometheus 延迟直方图解析与表模型。
//!
//! 从 views/latency.zig 拆出（视图层去重）。只解析 `zlstack_latency_*{stage=..}`
//! 指标，缺失值保持 null 而非 0。

const std = @import("std");

// ============================================================================
pub const HistStage = struct { key: []const u8, label: []const u8 };

/// 阶段名单与顺序取自 zlstack src/observability/trace.zig 的 `Stage` 枚举
/// （writePrometheusText 用 stageNamesPublic() 逐个导出，名字必须逐字一致）。
pub const HIST_STAGES = [_]HistStage{
    .{ .key = "accept", .label = "TCP 握手接入 (accept)" },
    .{ .key = "parse", .label = "请求解析 (parse)" },
    .{ .key = "route", .label = "会话路由 (route)" },
    .{ .key = "handler", .label = "业务处理 (handler)" },
    .{ .key = "response", .label = "响应构建 (response)" },
    .{ .key = "send", .label = "应用发送 (send)" },
    .{ .key = "complete", .label = "发送完成回收 (complete)" },
    .{ .key = "tx_enqueue", .label = "TX 入队 (tx_enqueue)" },
    .{ .key = "tx_send", .label = "TX 发送 (tx_send)" },
    .{ .key = "tx_flush", .label = "TX 刷写 (tx_flush)" },
    .{ .key = "ipc_close", .label = "IPC 关闭 (ipc_close)" },
    .{ .key = "send_prepare", .label = "发送准备 (send_prepare)" },
    .{ .key = "enqueue_tx", .label = "描述符入队 (enqueue_tx)" },
    .{ .key = "runtime_flush", .label = "运行时刷写 (runtime_flush)" },
    .{ .key = "backend_send", .label = "后端发送 (backend_send)" },
};

pub const HistRow = struct {
    stage: []const u8 = "",
    label: []const u8 = "",
    count: ?u64 = null,
    avg: ?f64 = null,
    p50: ?f64 = null,
    p90: ?f64 = null,
    p99: ?f64 = null,
    p999: ?f64 = null,
    max: ?f64 = null,

    pub fn hasSamples(self: HistRow) bool {
        return (self.count orelse 0) > 0;
    }
};

pub const Histogram = struct {
    rows: [HIST_STAGES.len]HistRow = [_]HistRow{.{}} ** HIST_STAGES.len,
    /// 出现带 stage 标签的 latency 指标的阶段数（0 = 这份导出里没有直方图）
    labeled: usize = 0,
    /// count>0 的阶段数（0 = 有导出但零样本）
    sampled: usize = 0,

    pub fn get(self: *const Histogram, stage: []const u8) ?HistRow {
        for (self.rows) |r| {
            if (std.mem.eql(u8, r.stage, stage)) return r;
        }
        return null;
    }
};

/// 取 `zlstack_latency_p99_us{stage="parse"} 30.1` 这类行的数值文本。
/// 必须匹配到 `{`：同名指标还有一行**无标签**的 `zlstack_latency_count 0`
/// （trace SHM 未初始化时的占位），把它当分位数会得出「全链路 0 延迟」的假健康。
pub fn promMetricValue(text: []const u8, metric: []const u8, stage: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (!std.mem.startsWith(u8, line, metric)) continue;
        const labels = line[metric.len..];
        if (labels.len == 0 or labels[0] != '{') continue;
        const tag = "stage=\"";
        const ti = std.mem.indexOf(u8, labels, tag) orelse continue;
        const kv = labels[ti + tag.len ..];
        if (!std.mem.startsWith(u8, kv, stage)) continue;
        const tail = kv[stage.len..];
        if (tail.len == 0 or tail[0] != '"') continue; // 防 "parse" 命中 "parse_x"
        const close = std.mem.indexOfScalar(u8, labels, '}') orelse continue;
        const val = std.mem.trim(u8, labels[close + 1 ..], " \t");
        if (val.len == 0) continue;
        return val;
    }
    return null;
}

fn promMetricInt(text: []const u8, metric: []const u8, stage: []const u8) ?u64 {
    const v = promMetricValue(text, metric, stage) orelse return null;
    return std.fmt.parseInt(u64, v, 10) catch null;
}

fn promMetricFloat(text: []const u8, metric: []const u8, stage: []const u8) ?f64 {
    const v = promMetricValue(text, metric, stage) orelse return null;
    return std.fmt.parseFloat(f64, v) catch null;
}

/// 把 Prometheus 文本里的逐阶段分位数收成表。缺失的分位数保持 null（渲染成 n/a），
/// 不用 0 填充——0 会被读成「这一级极快」。
pub fn collectHistogram(text: []const u8) Histogram {
    var h = Histogram{};
    for (HIST_STAGES, 0..) |st, i| {
        const row = HistRow{
            .stage = st.key,
            .label = st.label,
            .count = promMetricInt(text, "zlstack_latency_count", st.key),
            .avg = promMetricFloat(text, "zlstack_latency_avg_us", st.key),
            .p50 = promMetricFloat(text, "zlstack_latency_p50_us", st.key),
            .p90 = promMetricFloat(text, "zlstack_latency_p90_us", st.key),
            .p99 = promMetricFloat(text, "zlstack_latency_p99_us", st.key),
            .p999 = promMetricFloat(text, "zlstack_latency_p999_us", st.key),
            .max = promMetricFloat(text, "zlstack_latency_max_us", st.key),
        };
        h.rows[i] = row;
        if (row.count != null) h.labeled += 1;
        if (row.hasSamples()) h.sampled += 1;
    }
    return h;
}
