//! 无状态 CLI 命令处理器（log-level、sysctl、stats、mirror）。
const std = @import("std");
const out = @import("output.zig");
const views = @import("views.zig");
const format = @import("format.zig");
const client = @import("client.zig");
const shm_stats = @import("shm_stats.zig");
const verify_shm_mod = @import("verify_shm.zig");
const exit_codes = @import("exit_codes.zig");
const EXIT_USAGE = exit_codes.EXIT_USAGE;
const EXIT_DAEMON_UNREACHABLE = exit_codes.EXIT_DAEMON_UNREACHABLE;
const EXIT_DEGRADED = exit_codes.EXIT_DEGRADED;

pub const DEFAULT_DRIFT_TOLERANCE_PCT: f64 = 1.0;

const LOG_LEVELS = [_][]const u8{ "err", "warn", "info", "debug" };

pub fn executeLogLevel(
    allocator: std.mem.Allocator,
    sock_path: []const u8,
    extra_args: []const []const u8,
    is_json: bool,
) !void {
    const level = if (extra_args.len > 0) extra_args[0] else "";
    if (!isValidLogLevel(level)) {
        if (is_json) {
            views.printJsonError("log-level", "usage", "invalid log level", 0, EXIT_USAGE);
        } else {
            out.err("错误: log-level 需要指定级别，合法值: err | warn | info | debug（当前: '{s}'）\n", .{level});
        }
        std.process.exit(EXIT_USAGE);
    }

    const cmd = std.fmt.allocPrint(allocator, "log set-level {s}", .{level}) catch {
        out.err("错误: 命令拼接失败\n", .{});
        std.process.exit(EXIT_DEGRADED);
    };
    defer allocator.free(cmd);

    const resp = views.queryUds(allocator, sock_path, cmd) orelse {
        if (is_json) {
            views.printJsonUnreachable("log-level", sock_path);
        } else {
            views.warnDaemonUnreachable("log set-level", sock_path);
        }
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    };
    defer allocator.free(resp);

    const trimmed = std.mem.trim(u8, resp, " \r\n");
    // daemon 回显必须包含目标级别，否则说明它并不认这个命令（旧版本/不同语义）
    const acked = std.mem.indexOf(u8, trimmed, level) != null;

    if (is_json) {
        const escaped = views.jsonEscapeAlloc(allocator, trimmed) catch {
            views.printJsonEnvelope("log-level", "{\"error\":\"escape_failed\"}");
            return;
        };
        defer allocator.free(escaped);
        const data = std.fmt.allocPrint(allocator, "{{\"requested_level\":\"{s}\",\"acked\":{s},\"daemon_response\":\"{s}\"}}", .{ level, if (acked) "true" else "false", escaped }) catch {
            views.printJsonEnvelope("log-level", "{\"error\":\"buffer_overflow\"}");
            return;
        };
        defer allocator.free(data);
        views.printJsonEnvelope("log-level", data);
        if (!acked) std.process.exit(EXIT_DEGRADED);
        return;
    }

    if (acked) {
        out.print("{s}[✓] daemon 日志级别已调整为 {s}{s}{s}\n", .{ format.ansi(.green), format.ansi(.bold), level, format.ansi(.reset) });
        out.print("  daemon 回显: {s}\n\n提示: 级别改动只影响运行中的 zlstackd，重启后回到配置值。\n", .{trimmed});
    } else {
        // 不假装成功：daemon 没按预期回显就不能报 OK
        out.print("{s}[!] daemon 响应未确认级别已生效: {s}{s}\n", .{ format.ansi(.yellow), trimmed, format.ansi(.reset) });
        std.process.exit(EXIT_DEGRADED);
    }
}

pub fn executeSysctl(
    allocator: std.mem.Allocator,
    sock_path: []const u8,
    extra_args: []const []const u8,
    is_json: bool,
) !void {
    const cmd = buildSysctlDaemonCmd(allocator, extra_args) orelse {
        if (is_json) {
            views.printJsonError("sysctl", "usage", "failed to build sysctl command", 0, EXIT_USAGE);
        } else {
            out.err("错误: sysctl 参数拼接失败\n", .{});
        }
        std.process.exit(EXIT_USAGE);
    };
    defer allocator.free(cmd);

    const resp = views.queryUds(allocator, sock_path, cmd) orelse {
        if (is_json) {
            views.printJsonUnreachable("sysctl", sock_path);
        } else {
            views.warnDaemonUnreachable("sysctl", sock_path);
        }
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    };
    defer allocator.free(resp);

    const trimmed = std.mem.trim(u8, resp, " \r\n");
    const is_err = std.mem.startsWith(u8, trimmed, "error:");

    if (is_json) {
        const escaped = views.jsonEscapeAlloc(allocator, trimmed) catch {
            views.printJsonEnvelope("sysctl", "{\"error\":\"escape_failed\"}");
            return;
        };
        defer allocator.free(escaped);
        const data = std.fmt.allocPrint(allocator, "{{\"ok\":{s},\"output\":\"{s}\"}}", .{ if (is_err) "false" else "true", escaped }) catch {
            views.printJsonEnvelope("sysctl", "{\"error\":\"buffer_overflow\"}");
            return;
        };
        defer allocator.free(data);
        views.printJsonEnvelope("sysctl", data);
        if (is_err) std.process.exit(EXIT_DEGRADED);
        return;
    }

    if (is_err) {
        out.err("{s}\n", .{trimmed});
        std.process.exit(EXIT_DEGRADED);
    }
    out.print("{s}\n", .{trimmed});
}

pub fn executeStats(
    allocator: std.mem.Allocator,
    sock_path: []const u8,
    extra_args: []const []const u8,
    is_json: bool,
) !void {
    var verify_shm = false;
    for (extra_args) |arg| {
        if (std.mem.eql(u8, arg, "--verify-shm")) verify_shm = true;
    }

    if (verify_shm) {
        try verify_shm_mod.executeVerifyShm(allocator, sock_path, is_json, parseDriftTolerance(extra_args));
        return;
    }

    const resp = views.queryUds(allocator, sock_path, "show prometheus") orelse {
        // fail-closed：不可达时不输出伪指标，非零退出让监控流水线可感知
        if (is_json) {
            views.printJsonUnreachable("stats", sock_path);
        } else {
            views.warnDaemonUnreachable("prometheus", sock_path);
        }
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    };
    defer allocator.free(resp);

    if (is_json) {
        // 原始文本以转义后的 raw 字段携带。控制字符最坏膨胀到 6 倍（\uXXXX），
        // 固定 2x 缓冲会静默截断并输出非法 JSON，因此走动态转义。
        const escaped = views.jsonEscapeAlloc(allocator, resp) catch {
            views.printJsonEnvelope("stats", "{\"error\":\"escape_failed\"}");
            return;
        };
        defer allocator.free(escaped);
        const data = std.fmt.allocPrint(allocator, "{{\"format\":\"openmetrics_prometheus\",\"raw\":\"{s}\"}}", .{escaped}) catch {
            views.printJsonEnvelope("stats", "{\"error\":\"buffer_overflow\"}");
            return;
        };
        defer allocator.free(data);
        views.printJsonEnvelope("stats", data);
        return;
    }

    out.print("================================================================================\n", .{});
    out.print("  [Prometheus] OpenMetrics 标准时序指标导出快照\n", .{});
    out.print("================================================================================\n\n", .{});
    out.print("{s}\n", .{resp});
}

pub fn executeMirror(allocator: std.mem.Allocator, sock_path: []const u8, extra_args: []const []const u8, is_json: bool) !void {
    var c = client.Client.connect(allocator, sock_path) catch |err| {
        if (is_json) {
            views.printJsonUnreachable("mirror", sock_path);
        } else {
            const e = client.lastErrno();
            out.err("错误: 无法连接管理套接字 {s}: {any}——{s}（errno={d}）\n", .{ sock_path, err, client.describeErrno(e), @intFromEnum(e) });
        }
        std.process.exit(EXIT_DAEMON_UNREACHABLE);
    };
    defer c.deinit();

    var cmd_buf: [256]u8 = undefined;
    var cmd: []const u8 = "mirror status";

    if (extra_args.len > 0) {
        const sub = extra_args[0];
        if (std.mem.eql(u8, sub, "on") or std.mem.eql(u8, sub, "enable") or std.mem.eql(u8, sub, "start")) {
            var pos: usize = 0;
            const prefix = "mirror on";
            @memcpy(cmd_buf[0..prefix.len], prefix);
            pos += prefix.len;
            var truncated = false;
            for (extra_args[1..]) |arg| {
                if (pos + 1 + arg.len + 1 <= cmd_buf.len) {
                    cmd_buf[pos] = ' ';
                    pos += 1;
                    @memcpy(cmd_buf[pos .. pos + arg.len], arg);
                    pos += arg.len;
                } else {
                    truncated = true;
                }
            }
            // 失败即关闭（fail-closed）：参数超长直接拒绝执行
            if (truncated) {
                if (is_json) {
                    views.printJsonEnvelope("mirror", "{\"error\":\"command_too_long\"}");
                } else {
                    out.err("错误: mirror 命令参数过长（>256 字节），已拒绝执行\n", .{});
                }
                std.process.exit(EXIT_USAGE);
            }
            cmd = cmd_buf[0..pos];
        } else if (std.mem.eql(u8, sub, "off") or std.mem.eql(u8, sub, "disable") or std.mem.eql(u8, sub, "stop")) {
            cmd = "mirror off";
        } else if (std.mem.eql(u8, sub, "status")) {
            cmd = "mirror status";
        } else {
            // 未识别动作必须 fail-closed：旧实现静默回落到 `mirror status`，
            // 于是 `mirror enable` 这类写请求会「看起来成功了」，而实际什么都没改。
            if (is_json) {
                const data = std.fmt.allocPrint(allocator, "{{\"error\":\"unknown_action\",\"action\":\"{s}\"}}", .{sub}) catch
                    "{\"error\":\"unknown_action\"}";
                views.printJsonEnvelope("mirror", data);
            } else {
                out.err("错误: mirror 不支持动作 '{s}'，可用: on|enable|start / off|disable|stop / status\n", .{sub});
            }
            std.process.exit(EXIT_USAGE);
        }
    }

    const resp = c.sendCommand(cmd) catch |err| {
        if (is_json) {
            views.printJsonEnvelope("mirror", "{\"error\":\"command_failed\"}");
        } else {
            out.err("错误: 执行镜像命令失败: {any}\n", .{err});
        }
        return;
    };
    defer allocator.free(resp);

    if (is_json) {
        // P1#8: 统一路径 — 从 daemon 响应解析 k=v 字段，构建 JSON
        const dev = format.parseKvString(resp, "dev_name") orelse "none";
        const dev_escaped = try views.jsonEscapeAlloc(allocator, dev);
        defer allocator.free(dev_escaped);
        const data = try std.fmt.allocPrint(allocator,
            \\{{"enabled":{},"device":"{s}","sample_rate":{d},"port_filter":{d},"mirrored_packets":{d},"dropped_packets":{d},"queue_occupancy":{d},"ok":{}}}
        , .{
            std.mem.eql(u8, format.parseKvString(resp, "enabled") orelse "false", "true"),
            dev_escaped,
            format.parseKvInt(resp, "sample_rate"),
            format.parseKvInt(resp, "port_filter"),
            format.parseKvInt(resp, "mirrored_packets"),
            format.parseKvInt(resp, "dropped_packets"),
            format.parseKvInt(resp, "queue_occupancy"),
            std.mem.startsWith(u8, resp, "ok:") or std.mem.indexOf(u8, resp, "error:") == null,
        });
        defer allocator.free(data);
        views.printJsonEnvelope("mirror", data);
    } else {
        out.print("{s}", .{resp});
    }
}

pub fn buildSysctlDaemonCmd(allocator: std.mem.Allocator, extra_args: []const []const u8) ?[]const u8 {
    if (extra_args.len == 0) {
        return allocator.dupe(u8, "sysctl list") catch null;
    }
    const sub = extra_args[0];
    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "-a")) {
        return allocator.dupe(u8, "sysctl list") catch null;
    }
    if (std.mem.eql(u8, sub, "get") and extra_args.len >= 2) {
        return std.fmt.allocPrint(allocator, "sysctl get {s}", .{extra_args[1]}) catch null;
    }
    if ((std.mem.eql(u8, sub, "set") or std.mem.eql(u8, sub, "-w")) and extra_args.len >= 2) {
        if (extra_args.len >= 3) {
            return std.fmt.allocPrint(allocator, "sysctl set {s} {s}", .{ extra_args[1], extra_args[2] }) catch null;
        }
        return std.fmt.allocPrint(allocator, "sysctl set {s}", .{extra_args[1]}) catch null;
    }
    if (std.mem.indexOfScalar(u8, sub, '=') != null) {
        return std.fmt.allocPrint(allocator, "sysctl set {s}", .{sub}) catch null;
    }
    return std.fmt.allocPrint(allocator, "sysctl get {s}", .{sub}) catch null;
}

pub fn parseDriftTolerance(args: []const []const u8) f64 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        var value: ?[]const u8 = null;
        if (std.mem.eql(u8, arg, "--drift-tolerance")) {
            if (i + 1 < args.len) {
                value = args[i + 1];
                i += 1;
            }
        } else if (std.mem.startsWith(u8, arg, "--drift-tolerance=")) {
            value = arg["--drift-tolerance=".len..];
        }
        const v = value orelse continue;
        const pct = std.fmt.parseFloat(f64, v) catch {
            out.err("[!] --drift-tolerance 取值 {s} 不可解析，按默认 {d:.2}% 处理\n", .{ v, DEFAULT_DRIFT_TOLERANCE_PCT });
            return DEFAULT_DRIFT_TOLERANCE_PCT;
        };
        if (pct < 0 or std.math.isNan(pct)) {
            out.err("[!] --drift-tolerance 取值 {s} 不合法（须 ≥0），按默认 {d:.2}% 处理\n", .{ v, DEFAULT_DRIFT_TOLERANCE_PCT });
            return DEFAULT_DRIFT_TOLERANCE_PCT;
        }
        return pct;
    }
    return DEFAULT_DRIFT_TOLERANCE_PCT;
}

pub fn isValidLogLevel(level: []const u8) bool {
    for (LOG_LEVELS) |l| {
        if (std.mem.eql(u8, l, level)) return true;
    }
    return false;
}
