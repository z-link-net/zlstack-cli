//! 系统容量视图：并发连接、SPSC 深度、环水位。
const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

// 重导出共享辅助函数，供本模块使用。
const queryUds = common.queryUds;
const printJsonEnvelope = common.printJsonEnvelope;
const jsonSection = common.jsonSection;
const printJsonUnreachable = common.printJsonUnreachable;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

// ============================================================================
// 7. 动态容量与瓶颈分析 (capacity)
// ============================================================================
pub fn renderCapacity(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    if (is_json) {
        const cap_opt_json = queryUds(allocator, sock_path, "show capacity-json");
        defer if (cap_opt_json) |s| allocator.free(s);
        if (cap_opt_json != null) {
            // 直通也要过 jsonSection：daemon 不认 `-json` 变体时回的是文本，原样塞进信封会得到非法 JSON。
            printJsonEnvelope("capacity", jsonSection(cap_opt_json));
            return;
        }
        // fail-closed：不可达时输出显式错误状态
        printJsonUnreachable("capacity", sock_path);
        return;
    }
    const cap_opt = queryUds(allocator, sock_path, "show capacity");
    const cap_str = cap_opt orelse "";
    defer if (cap_opt) |s| allocator.free(s);

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[8级流水线动态容量与瓶颈模型] 8-Stage Pipeline Capacity & Bottleneck Model{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    if (cap_opt == null) {
        warnDaemonUnreachable("capacity 遥测 (show capacity)", sock_path);
    }

    // P3#21: 改用行分割解析，兼容 " | " 分隔和换行分隔两种格式
    var lines = std.mem.tokenizeAny(u8, cap_str, "\n");
    while (lines.next()) |line| {
        // 每行内仍可能有 " | " 分隔的子段
        var parts = std.mem.tokenizeSequence(u8, line, " | ");
        while (parts.next()) |part| {
            const p = std.mem.trim(u8, part, " \r\n");
            if (std.mem.startsWith(u8, p, "CAPACITY")) {
                out.print("  {s}采样窗口:{s} {s}\n\n", .{ format.ansi(.bold), format.ansi(.reset), p });
                out.print("  {s:<20} {s}\n", .{ "PIPELINE STAGE", "METRICS (Arr/s, Proc/s, Util%, Queue Depth, Wait, Svc)" });
                out.print("  {s}\n", .{"-" ** 90});
            } else if (std.mem.startsWith(u8, p, "system_capacity=") or std.mem.startsWith(u8, p, "bottleneck=")) {
                out.print("\n  {s}>>> 最终研判:{s} {s}{s}{s}\n", .{ format.ansi(.bold), format.ansi(.reset), format.ansi(.green), p, format.ansi(.reset) });
            } else {
                out.print("  • {s}\n", .{p});
            }
        }
    }
}

test "capacity: parse capacity summary" {
    const testing = std.testing;
    // P3#21: 测试行分割解析
    const sample = "CAPACITY sample_window=1000ms\nsystem_capacity=100000\nbottleneck=Stage 6";
    var lines = std.mem.tokenizeAny(u8, sample, "\n");
    const part1 = lines.next().?;
    const part2 = lines.next().?;
    const part3 = lines.next().?;
    try testing.expect(std.mem.startsWith(u8, part1, "CAPACITY"));
    try testing.expect(std.mem.startsWith(u8, part2, "system_capacity="));
    try testing.expect(std.mem.startsWith(u8, part3, "bottleneck="));

    // 同时兼容 " | " 分隔
    const sample2 = "CAPACITY sample_window=1000ms | system_capacity=100000 | bottleneck=Stage 6";
    var it2 = std.mem.tokenizeSequence(u8, sample2, " | ");
    const p1 = it2.next().?;
    const p2 = it2.next().?;
    try testing.expect(std.mem.startsWith(u8, p1, "CAPACITY"));
    try testing.expect(std.mem.startsWith(u8, p2, "system_capacity="));
}
