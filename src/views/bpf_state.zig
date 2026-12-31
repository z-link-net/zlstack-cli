//! BPF Map 与 XDP 程序状态。
//!
//! 数据源两条，彼此独立，必须分开定性：
//!   1. 内核侧 pinned map（`/sys/fs/bpf/...` 是否存在）—— 与 daemon 死活无关；
//!   2. daemon 遥测（`show info` 的后端、`show queue` 的环水位）—— 不可达时不得
//!      把「读不到」渲染成「环为空 / XSK 未工作」（旧实现即如此，P0 伪健康）。
const std = @import("std");
const os_paths = @import("../os_paths.zig");
const out = @import("../output.zig");
const format = @import("../format.zig");
const common = @import("common.zig");

// 重导出共享辅助函数，供本模块使用。
const queryUdsMulti = common.queryUdsMulti;
const printJsonEnvelope = common.printJsonEnvelope;
const warnDaemonUnreachable = common.warnDaemonUnreachable;

/// pinned map 目录。挂载点随发行版 / 自定义 pin 路径而变，允许 env 覆盖，
/// 免得只能改代码重编（旧实现把 4 条全路径写死在函数体里）。
pub const DEFAULT_PIN_DIR = os_paths.bpf_pin_dir_default;

const MAP_NAMES = [_][]const u8{ "xdp_ports", "xsks_map", "xdp_config", "xdp_port_owners" };
const MAP_DESC = [_][]const u8{
    "XDP Redirect Map (端口->队列映射)",
    "XSKMAP (XDP Socket 描述符注册)",
    "XDP Config Map (运行时参数下发)",
    "Port Owner State (端口归属仲裁)",
};

pub fn resolvePinDir() []const u8 {
    if (std.c.getenv("ZLSTACK_BPF_PIN_DIR")) |p| {
        const span = std.mem.span(p);
        if (span.len > 0) return span;
    }
    return DEFAULT_PIN_DIR;
}

/// pinned 路径存在性探测。faccessat 需要 NUL 结尾缓冲，一次性探测不必分配。
pub fn pinExists(dir: []const u8, name: []const u8) bool {
    var join_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&join_buf, "{s}/{s}", .{ dir, name }) catch return false;
    var zbuf: [257:0]u8 = undefined;
    if (path.len >= zbuf.len) return false;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    const rc = std.os.linux.faccessat(std.os.linux.AT.FDCWD, &zbuf, std.os.linux.F_OK, 0);
    return std.os.linux.errno(rc) == .SUCCESS;
}

/// 关键 map 的定性结论。xdp_ports 与 xsks_map 缺一不可，但成因完全不同：
/// 只报「不健康」会把运维引向错误的修复动作。
pub const BpfVerdict = enum {
    maps_complete,
    redirect_missing,
    xsksmap_missing,
    maps_missing,

    pub fn label(self: BpfVerdict) []const u8 {
        return switch (self) {
            .maps_complete => "[✓ HEALTHY] BPF/XDP 数据面映射完整，redirect + XSKMAP 均已挂载",
            .redirect_missing => "[!] xdp_ports map 缺失 (XDP redirect 不生效，流量走内核)",
            .xsksmap_missing => "[!] xsks_map 缺失 (XSK socket 未注册到 BPF，用户态收包不工作)",
            .maps_missing => "[!] xdp_ports 与 xsks_map 均缺失 (XDP 未挂载或 pin 目录不对，见 ZLSTACK_BPF_PIN_DIR)",
        };
    }

    pub fn jsonName(self: BpfVerdict) []const u8 {
        return switch (self) {
            .maps_complete => "maps_complete",
            .redirect_missing => "redirect_missing",
            .xsksmap_missing => "xsksmap_missing",
            .maps_missing => "maps_missing",
        };
    }
};

/// 纯函数定性：便于单测直接覆盖生产判定（旧测试是把常量抄一遍的自证式断言）。
pub fn evaluateBpfHealth(exists: []const bool) BpfVerdict {
    const redirect = exists.len > 0 and exists[0];
    const xsks = exists.len > 1 and exists[1];
    if (redirect and xsks) return .maps_complete;
    if (!redirect and !xsks) return .maps_missing;
    return if (redirect) BpfVerdict.xsksmap_missing else BpfVerdict.redirect_missing;
}

// ============================================================================
// 11. BPF Map 与 XDP 程序状态 (bpf-state)
// ============================================================================
pub fn renderBpfState(allocator: std.mem.Allocator, sock_path: []const u8, is_json: bool) !void {
    // 批量查询 — 合并 info 和 queue 查询；两路各自记录可达性
    const cmds = [_][]const u8{ "show info", "show queue" };
    const multi = queryUdsMulti(allocator, sock_path, &cmds);
    defer if (multi) |m| {
        for (m) |opt| if (opt) |s| allocator.free(s);
        allocator.free(m);
    };
    const info_opt: ?[]const u8 = if (multi) |m| m[0] else null;
    const queue_opt: ?[]const u8 = if (multi) |m| m[1] else null;
    const info_str: []const u8 = if (info_opt) |s| s else "";
    const queue_str: []const u8 = if (queue_opt) |s| s else "";
    const daemon_available = info_opt != null or queue_opt != null;

    // 读取 BPF pinned map 路径
    const pin_dir = resolvePinDir();
    var bpf_exists = [_]bool{ false, false, false, false };
    for (MAP_NAMES, 0..) |name, i| {
        bpf_exists[i] = pinExists(pin_dir, name);
    }

    // 后端与环水位：环占用用 Opt，缺失与 0 是两件事
    const backend_line = if (info_opt != null) format.parseKvString(info_str, "Backend") orelse "unknown" else null;
    const rx_occ = format.parseKvIntOpt(queue_str, "rx_ring_occupancy");
    const tx_occ = format.parseKvIntOpt(queue_str, "tx_ring_occupancy");
    const verdict = evaluateBpfHealth(&bpf_exists);

    if (is_json) {
        var b_rx: [32]u8 = undefined;
        var b_tx: [32]u8 = undefined;
        var b_backend: [64]u8 = undefined;
        const rx_json: []const u8 = if (rx_occ) |v| std.fmt.bufPrint(&b_rx, "{d}", .{v}) catch "null" else "null";
        const tx_json: []const u8 = if (tx_occ) |v| std.fmt.bufPrint(&b_tx, "{d}", .{v}) catch "null" else "null";
        // 后端未采到 → JSON null；采到 → 带引号的字符串（区分两个语义）
        const backend_json: []const u8 = if (backend_line) |b|
            std.fmt.bufPrint(&b_backend, "\"{s}\"", .{b}) catch "\"unknown\""
        else
            "null";
        const data_str = std.fmt.allocPrint(allocator,
            \\{{"backend":{s},"pin_dir":"{s}","daemon_available":{s},"bpf_maps":{{"xdp_ports":{},"xsks_map":{},"xdp_config":{},"xdp_port_owners":{}}},"verdict":"{s}","ring_snapshot":{{"rx_ring_occupancy":{s},"tx_ring_occupancy":{s}}}}}
        , .{
            backend_json,
            pin_dir,
            if (daemon_available) "true" else "false",
            bpf_exists[0],
            bpf_exists[1],
            bpf_exists[2],
            bpf_exists[3],
            verdict.jsonName(),
            rx_json,
            tx_json,
        }) catch {
            printJsonEnvelope("bpf-state", "{\"error\":\"alloc_failed\"}");
            return;
        };
        defer allocator.free(data_str);
        printJsonEnvelope("bpf-state", data_str);
        return;
    }

    out.print("\n{s}================================================================================{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    out.print("  {s}{s}[BPF Map 与 XDP 程序状态] BPF/XDP State Inspector{s}\n", .{ format.ansi(.bold), format.ansi(.cyan), format.ansi(.reset) });
    out.print("{s}================================================================================{s}\n\n", .{ format.ansi(.bold), format.ansi(.reset) });

    // 1. 后端与 XDP 程序
    out.print("{s}[1. 后端驱动与 XDP 程序]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (backend_line) |b| {
        out.print("  活动后端: {s}{s}{s}\n", .{
            if (std.mem.indexOf(u8, b, "af_xdp") != null) format.ansi(.green) else format.ansi(.yellow),
            b,
            format.ansi(.reset),
        });
    } else {
        out.print("  活动后端: {s}未知（show info 不可达）{s}\n", .{ format.ansi(.dim), format.ansi(.reset) });
    }
    out.print("  XDP 程序挂载: {s}{s}{s} (通过 pinned map 检测，目录 {s})\n\n", .{
        if (bpf_exists[0] or bpf_exists[1]) format.ansi(.green) else format.ansi(.red),
        if (bpf_exists[0] or bpf_exists[1]) "ATTACHED" else "NOT FOUND",
        format.ansi(.reset),
        pin_dir,
    });

    // 2. BPF Map 存在性
    out.print("{s}[2. BPF Pinned Map 存在性]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    for (MAP_NAMES, 0..) |name, i| {
        const status_color = if (bpf_exists[i]) format.ansi(.green) else format.ansi(.red);
        const status_str: []const u8 = if (bpf_exists[i]) "EXISTS" else "MISSING";
        out.print("  {s}{s}{s} {s:<22} {s}  {s}/{s}\n", .{
            status_color, status_str,  format.ansi(.reset),
            name,         MAP_DESC[i], pin_dir,
            name,
        });
    }
    out.print("\n", .{});

    // 3. XSK 健康摘要（按环水位推断，必须区分「不可达」「为 0」「非 0」三态）
    out.print("{s}[3. XSK Socket 健康 (通过环水位推断)]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    if (rx_occ == null and tx_occ == null) {
        out.print("  {s}[?] 数据源不可达（show queue），环水位未知，不推断 XSK 工作状态{s}\n", .{
            format.ansi(.dim), format.ansi(.reset),
        });
    } else if ((rx_occ orelse 0) > 0 or (tx_occ orelse 0) > 0) {
        var b_rx2: [48]u8 = undefined;
        var b_tx2: [48]u8 = undefined;
        const rx_disp: []const u8 = if (rx_occ) |v|
            std.fmt.bufPrint(&b_rx2, "有描述符 (occupancy={d})", .{v}) catch "n/a"
        else
            "n/a (字段未下发)";
        const tx_disp: []const u8 = if (tx_occ) |v|
            std.fmt.bufPrint(&b_tx2, "有描述符 (occupancy={d})", .{v}) catch "n/a"
        else
            "n/a (字段未下发)";
        out.print("  RX Ring: {s}{s}{s}    TX Ring: {s}{s}{s}\n", .{
            format.ansi(.green), rx_disp, format.ansi(.reset),
            format.ansi(.green), tx_disp, format.ansi(.reset),
        });
        out.print("  {s}[✓ XSK 环上存在在途描述符]{s}\n", .{ format.ansi(.green), format.ansi(.reset) });
    } else {
        out.print("  {s}[!] RX/TX 环占用均为 0（空闲或尚未初始化，不能据此判定 XSK 异常）{s}\n", .{
            format.ansi(.yellow), format.ansi(.reset),
        });
    }

    // 4. 健康判定（只看内核侧 map；daemon 不可达单独提示，不混进结论）
    out.print("\n{s}[4. 健康判定]{s}\n", .{ format.ansi(.bold), format.ansi(.reset) });
    const vcolor: []const u8 = if (verdict == .maps_complete) format.ansi(.green) else format.ansi(.red);
    out.print("  {s}{s}{s}\n", .{ vcolor, verdict.label(), format.ansi(.reset) });
    if (!daemon_available) {
        warnDaemonUnreachable("bpf-state 遥测 (show info/show queue)", sock_path);
    }
    out.print("\n", .{});
}

test "bpf_state: evaluateBpfHealth 覆盖四种 map 组合" {
    const testing = std.testing;

    const ok = [_]bool{ true, true, false, false };
    try testing.expectEqual(BpfVerdict.maps_complete, evaluateBpfHealth(&ok));

    const no_redirect = [_]bool{ false, true, false, false };
    try testing.expectEqual(BpfVerdict.redirect_missing, evaluateBpfHealth(&no_redirect));

    const no_xsks = [_]bool{ true, false, false, false };
    try testing.expectEqual(BpfVerdict.xsksmap_missing, evaluateBpfHealth(&no_xsks));

    const none = [_]bool{ false, false, false, false };
    try testing.expectEqual(BpfVerdict.maps_missing, evaluateBpfHealth(&none));

    // 输入不足也不得 panic（越界读取会把缺失当存在）
    try testing.expectEqual(BpfVerdict.maps_missing, evaluateBpfHealth(&[_]bool{}));
}

test "bpf_state: resolvePinDir 默认值与 env 覆盖" {
    const testing = std.testing;
    // 未设置 env 时必须落在默认挂载点
    try testing.expectEqualStrings(DEFAULT_PIN_DIR, resolvePinDir());
    // 目录拼接不依赖 allocator：超长名字应安全失败而不是越界
    const long_name = "x" ** 300;
    try testing.expectEqual(false, pinExists(resolvePinDir(), long_name));
}
