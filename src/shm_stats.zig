//! stats.bin 文件布局在 CLI 侧的唯一定义处。
//!
//! 存在理由：同一份 stats.bin 头此前在 `main.zig probeShmStats`（extern struct）
//! 与 `doctor.zig probeStatsFile`（手写 `bytes[4..6]` 偏移）各写一遍，abi 一变
//! 只会改其中一处，另一处**静默读出错值**。上游权威定义是 zlstack 侧写入方
//! `src/observability/stats_reader.zig`（StatsFileHeader + StatsSnapshot）；
//! CLI 不能跨仓 import，因此这里保留一份**带编译期布局断言**的镜像定义，
//! 并由 `scripts/gate/check_cli_daemon_key_contract.py` 做跨仓一致性门禁。
//!
//! 本模块只做解析，不做 IO：解析是纯函数，可被单测直接覆盖。
const std = @import("std");
const abi = @import("zlstack_abi");

/// 'ZLST'。与 daemon `mgmt_server.StatsFileHeader.magic` 同源。
pub const MAGIC: u32 = abi.contract.magic.stats_file;
/// 当前唯一受支持的快照版本；不认识的版本一律按 unknown 处理（不猜字段）。
pub const VERSION: u16 = abi.contract.stats_file_version;
/// 快照前缀长度（对账所需 5 个 u64）：doctor / main 共用，避免各自 @sizeOf 口径漂移。
pub const SNAPSHOT_PREFIX_SIZE = @sizeOf(SnapshotPrefix);

/// 文件头（16B）：magic / version / flags / snapshot_size / reserved
pub const FileHeader = extern struct {
    magic: u32,
    version: u16,
    flags: u16,
    snapshot_size: u32,
    reserved: u32,
};

/// StatsSnapshot 前 5 个 u64（rx/tx/rx_bytes/tx_bytes/errors）。
/// 字段顺序必须与 daemon `StatsSnapshot` 逐字对齐——extern struct 不做重排。
pub const SnapshotPrefix = extern struct {
    rx_packets: u64,
    tx_packets: u64,
    rx_bytes: u64,
    tx_bytes: u64,
    errors: u64,
};

comptime {
    // 布局即跨仓契约：任一尺寸变化都会在这里编译失败，而不是运行时读出错值
    if (@sizeOf(FileHeader) != 16) @compileError("stats.bin header must stay 16 bytes (daemon contract)");
    if (@sizeOf(SnapshotPrefix) != 40) @compileError("stats snapshot prefix must stay 5 x u64 (daemon contract)");
}

/// 快照格式定性。`unknown` 表示「拿到了字节但解释不了」，调用方必须输出 SKIP，
/// 不得把 unknown 渲染成全 0 计数（那会被读成「流量为 0」而非「读不到」）。
pub const Format = enum {
    versioned,
    unknown,

    pub fn label(self: Format) []const u8 {
        return switch (self) {
            .versioned => "versioned",
            .unknown => "unknown",
        };
    }
};

pub const Snapshot = struct {
    format: Format = .unknown,
    version: u16 = 0,
    snapshot_size: u32 = 0,
    byte_len: usize = 0,
    rx_packets: u64 = 0,
    tx_packets: u64 = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    errors: u64 = 0,

    pub fn isReadable(self: Snapshot) bool {
        return self.format != .unknown;
    }
};

/// 解析 stats.bin 原始字节。长度不足、魔数不符、版本不认识一律 `unknown`。
pub fn parse(bytes: []const u8) Snapshot {
    if (bytes.len >= @sizeOf(FileHeader)) {
        var hdr: FileHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), bytes[0..@sizeOf(FileHeader)]);
        if (hdr.magic == MAGIC) {
            if (hdr.version != VERSION) return .{ .byte_len = bytes.len, .version = hdr.version };
            if (hdr.snapshot_size < @sizeOf(SnapshotPrefix)) return .{ .byte_len = bytes.len, .version = hdr.version };
            const off = @sizeOf(FileHeader);
            if (bytes.len < off + @sizeOf(SnapshotPrefix)) return .{ .byte_len = bytes.len, .version = hdr.version };
            var pre: SnapshotPrefix = undefined;
            @memcpy(std.mem.asBytes(&pre), bytes[off..][0..@sizeOf(SnapshotPrefix)]);
            return .{
                .format = .versioned,
                .version = hdr.version,
                .snapshot_size = hdr.snapshot_size,
                .byte_len = bytes.len,
                .rx_packets = pre.rx_packets,
                .tx_packets = pre.tx_packets,
                .rx_bytes = pre.rx_bytes,
                .tx_bytes = pre.tx_bytes,
                .errors = pre.errors,
            };
        }
    }
    // 无魔数或版本头不完整：读不懂即 unknown，不做裸快照兼容。
    return .{ .byte_len = bytes.len };
}

/// 测试与 doctor 展示用的编码辅助：按同一份定义生成字节流（避免测试各抄一遍偏移）。
pub fn encode(buf: []u8, snap: Snapshot) ![]const u8 {
    const need = @sizeOf(FileHeader) + @sizeOf(SnapshotPrefix);
    if (buf.len < need) return error.BufferTooSmall;
    const hdr = FileHeader{
        .magic = MAGIC,
        .version = VERSION,
        .flags = 0,
        .snapshot_size = @sizeOf(SnapshotPrefix),
        .reserved = 0,
    };
    @memcpy(buf[0..@sizeOf(FileHeader)], std.mem.asBytes(&hdr));
    const pre = SnapshotPrefix{
        .rx_packets = snap.rx_packets,
        .tx_packets = snap.tx_packets,
        .rx_bytes = snap.rx_bytes,
        .tx_bytes = snap.tx_bytes,
        .errors = snap.errors,
    };
    @memcpy(buf[@sizeOf(FileHeader)..need], std.mem.asBytes(&pre));
    return buf[0..need];
}

pub const EncodeError = error{BufferTooSmall};

// ============================================================================
// 交叉对账：UDS 瞬时快照 vs SHM 快照，逐字段独立容差。
// 旧实现只比 rx_packets，tx/errors 完全不参与裁决：口径漂移恰好落在 tx 时，
// 哨兵会输出「PASS」并把错误结论送进监控门禁。
// ============================================================================

/// 参与对账的计数器集合（两侧都取这 5 个字段）。
pub const Counters = struct {
    rx_packets: u64 = 0,
    tx_packets: u64 = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    errors: u64 = 0,

    pub fn field(self: Counters, i: usize) u64 {
        return switch (i) {
            0 => self.rx_packets,
            1 => self.tx_packets,
            2 => self.rx_bytes,
            3 => self.tx_bytes,
            else => self.errors,
        };
    }
};

pub const FIELD_NAMES = [_][]const u8{ "rx_packets", "tx_packets", "rx_bytes", "tx_bytes", "errors" };
pub const FIELD_COUNT = FIELD_NAMES.len;

/// 单字段偏差百分比：以两侧较大值为分母（两侧皆 0 视为 0%）。
pub fn driftPct(a: u64, b: u64) f64 {
    const diff: u64 = if (a >= b) a - b else b - a;
    const max_val = @max(a, b);
    if (max_val == 0) return 0.0;
    return @as(f64, @floatFromInt(diff)) * 100.0 / @as(f64, @floatFromInt(max_val));
}

/// 一个字段的对账结论。
pub const FieldVerdict = struct {
    name: []const u8,
    uds: u64,
    shm: u64,
    drift_pct: f64,
    within_tolerance: bool,
};

/// 逐字段对账：每个字段独立判定，任一超容差即整体不通过。
/// `tolerance_pct` 由 `--drift-tolerance` 提供（默认 1.0）。
/// out 至少 FIELD_COUNT 个槽位；返回写入条数。
pub fn reconcile(uds: Counters, shm: Counters, tolerance_pct: f64, out: []FieldVerdict) usize {
    var n: usize = 0;
    while (n < FIELD_COUNT and n < out.len) : (n += 1) {
        const uv = uds.field(n);
        const sv = shm.field(n);
        const d = driftPct(uv, sv);
        out[n] = .{
            .name = FIELD_NAMES[n],
            .uds = uv,
            .shm = sv,
            .drift_pct = d,
            .within_tolerance = d <= tolerance_pct,
        };
    }
    return n;
}

/// 整体是否通过（全部字段都在容差内）。空集合视为不通过：没有字段可比就没有结论。
pub fn allWithin(verdicts: []const FieldVerdict) bool {
    if (verdicts.len == 0) return false;
    for (verdicts) |v| {
        if (!v.within_tolerance) return false;
    }
    return true;
}

/// 最大偏差（用于一行摘要展示与 JSON 的 drift_pct 字段）。
pub fn maxDrift(verdicts: []const FieldVerdict) f64 {
    var m: f64 = 0.0;
    for (verdicts) |v| {
        if (v.drift_pct > m) m = v.drift_pct;
    }
    return m;
}

/// 首个超容差字段名（没有则返回 null）：让运维一眼看到是哪个口径漂了。
pub fn firstExceeding(verdicts: []const FieldVerdict) ?[]const u8 {
    for (verdicts) |v| {
        if (!v.within_tolerance) return v.name;
    }
    return null;
}

test "shm_stats: versioned 头 + 前 5 字段解析" {
    const testing = std.testing;
    var raw: [1024]u8 = undefined;
    const bytes = try encode(&raw, .{ .rx_packets = 1000, .tx_packets = 900, .rx_bytes = 64_000, .tx_bytes = 60_000, .errors = 3 });
    const snap = parse(bytes);
    try testing.expectEqual(Format.versioned, snap.format);
    try testing.expectEqual(@as(u16, VERSION), snap.version);
    try testing.expectEqual(@as(u64, 1000), snap.rx_packets);
    try testing.expectEqual(@as(u64, 900), snap.tx_packets);
    try testing.expectEqual(@as(u64, 64_000), snap.rx_bytes);
    try testing.expectEqual(@as(u64, 60_000), snap.tx_bytes);
    try testing.expectEqual(@as(u64, 3), snap.errors);
}

test "shm_stats: 读不懂就是 unknown，绝不返回全 0 快照冒充「计数为 0」" {
    const testing = std.testing;
    // 太短
    try testing.expectEqual(Format.unknown, parse("short").format);
    // 魔数不符
    try testing.expectEqual(Format.unknown, parse("JUNKJUNK").format);
    // 魔数对但版本不认识
    var raw: [1024]u8 = undefined;
    const bytes = try encode(&raw, .{ .rx_packets = 7 });
    var mutated: [@sizeOf(FileHeader) + @sizeOf(SnapshotPrefix)]u8 = undefined;
    @memcpy(mutated[0..bytes.len], bytes);
    const bad_ver: u16 = 9;
    @memcpy(mutated[4..6], std.mem.asBytes(&bad_ver));
    try testing.expectEqual(Format.unknown, parse(&mutated).format);
    // 截断：文件头在但快照不全
    try testing.expectEqual(Format.unknown, parse(bytes[0..20]).format);
}

test "shm_stats: 逐字段对账——tx 漂移也必须被抓住（旧实现只看 rx）" {
    const testing = std.testing;
    var verdicts: [FIELD_COUNT]FieldVerdict = undefined;

    const uds = Counters{ .rx_packets = 1000, .tx_packets = 1000, .rx_bytes = 8000, .tx_bytes = 8000, .errors = 0 };
    // rx 完全一致、tx 漂 5%：整体必须判不通过
    const shm = Counters{ .rx_packets = 1000, .tx_packets = 950, .rx_bytes = 8000, .tx_bytes = 8000, .errors = 0 };
    const n = reconcile(uds, shm, 1.0, &verdicts);
    try testing.expectEqual(FIELD_COUNT, n);
    try testing.expect(verdicts[0].within_tolerance); // rx 一致
    try testing.expect(!verdicts[1].within_tolerance); // tx 漂 5%
    try testing.expectEqualStrings("tx_packets", firstExceeding(&verdicts).?);
    try testing.expect(!allWithin(&verdicts));
    try testing.expectApproxEqAbs(@as(f64, 5.0), maxDrift(&verdicts), 0.001);
}

test "shm_stats: 容差可调 + 两侧皆 0 不算漂移 + 空集合不判通过" {
    const testing = std.testing;
    var verdicts: [FIELD_COUNT]FieldVerdict = undefined;
    const uds = Counters{ .rx_packets = 1000, .tx_packets = 1000 };
    const shm = Counters{ .rx_packets = 990, .tx_packets = 1000 };

    // 10/1000 = 1.0%：默认容差 1.0 内（<= 语义），收紧到 0.5 就超差
    _ = reconcile(uds, shm, 1.0, &verdicts);
    try testing.expect(allWithin(&verdicts));
    _ = reconcile(uds, shm, 0.5, &verdicts);
    try testing.expect(!verdicts[0].within_tolerance); // 收紧后同一读数超差
    try testing.expectApproxEqAbs(@as(f64, 1.0), maxDrift(&verdicts), 0.001);

    // 两侧都是 0：不算漂移（不能因为 0/0 就报 NaN 或直接判失败）
    _ = reconcile(.{}, .{}, 0.0, &verdicts);
    try testing.expect(allWithin(&verdicts));

    // 空集合没有可比字段 → 不判通过
    try testing.expect(!allWithin(verdicts[0..0]));
}
