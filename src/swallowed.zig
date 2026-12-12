//! zlstack-cli 子进程/捕获路径的吞错计数点。
//!
//! 规范：禁止裸 `catch {}`。没有返回通道时至少累加原子计数，避免 OOM 或
//! 子进程管道异常导致输出被静默截断。

const std = @import("std");

pub const Site = enum(u8) {
    child_stdin,
    child_wait,
    capture_append,
};

const SLOT_COUNT = 4;

var counters = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)} ** SLOT_COUNT;

comptime {
    if (@typeInfo(Site).@"enum".fields.len > SLOT_COUNT) @compileError("Site 分类超过 SLOT_COUNT");
}

pub inline fn note(site: Site) void {
    _ = counters[@intFromEnum(site)].fetchAdd(1, .monotonic);
}

pub inline fn count(site: Site) u64 {
    return counters[@intFromEnum(site)].load(.monotonic);
}

test "swallowed: capture append counter accumulates" {
    const before = count(.capture_append);
    note(.capture_append);
    try std.testing.expectEqual(before + 1, count(.capture_append));
}
