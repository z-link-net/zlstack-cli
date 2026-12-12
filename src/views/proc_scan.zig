//! /proc 进程扫描与 sockets 文本富化。
//!
//! 从 views/ss.zig 拆出（视图层去重）。这里只做 Linux 进程/映射探测，
//! 不依赖 UDS 查询或输出格式。

const std = @import("std");
const os_paths = @import("../os_paths.zig");

/// 记录 App ID 与对应 Linux 本地进程名与 PID 的映射。
pub const AppProcMap = struct {
    names: [64][32]u8 = [_][32]u8{[_]u8{0} ** 32} ** 64,
    lens: [64]u8 = [_]u8{0} ** 64,
    pids: [64]i32 = [_]i32{0} ** 64,

    pub fn getName(self: *const AppProcMap, app_id: u32) ?[]const u8 {
        if (app_id >= 64) return null;
        const len = self.lens[app_id];
        if (len == 0) return null;
        return self.names[app_id][0..len];
    }
};

/// 扫描 /proc 获取所有映射了 zlstack_shm_pool_{app_id}_* 的应用进程名。
pub fn scanAppProcesses() AppProcMap {
    var map = AppProcMap{};
    const dir = std.c.opendir(os_paths.proc_root) orelse return map;
    defer _ = std.c.closedir(dir);

    while (std.c.readdir(dir)) |entry| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.*.name)));
        if (name.len == 0 or name[0] < '0' or name[0] > '9') continue;
        const pid = std.fmt.parseInt(i32, name, 10) catch continue;
        if (pid <= 0) continue;

        var maps_path_buf: [64:0]u8 = undefined;
        const maps_path = std.fmt.bufPrintZ(&maps_path_buf, os_paths.proc_pid_maps_fmt, .{pid}) catch continue;
        const maps_fd = std.os.linux.open(maps_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
        if (std.os.linux.errno(maps_fd) != .SUCCESS) continue;
        const imaps_fd: i32 = @intCast(maps_fd);
        defer _ = std.os.linux.close(imaps_fd);

        var buf: [4096]u8 = undefined;
        var found_app_id: ?u32 = null;
        while (true) {
            const rc = std.os.linux.read(imaps_fd, &buf, buf.len);
            if (std.os.linux.errno(rc) != .SUCCESS) break;
            const bytes_read: usize = @intCast(rc);
            if (bytes_read == 0) break;
            const slice = buf[0..bytes_read];
            const needle = "zlstack_shm_pool_";
            if (std.mem.indexOf(u8, slice, needle)) |idx| {
                const rest = slice[idx + needle.len ..];
                if (std.mem.indexOfScalar(u8, rest, '_')) |end_idx| {
                    found_app_id = std.fmt.parseInt(u32, rest[0..end_idx], 10) catch null;
                    break;
                }
            }
        }

        if (found_app_id) |app_id| {
            if (app_id > 0 and app_id < 64) {
                map.pids[app_id] = pid;
                var comm_path_buf: [64:0]u8 = undefined;
                const comm_path = std.fmt.bufPrintZ(&comm_path_buf, os_paths.proc_pid_comm_fmt, .{pid}) catch continue;
                const comm_fd = std.os.linux.open(comm_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
                if (std.os.linux.errno(comm_fd) == .SUCCESS) {
                    const icomm_fd: i32 = @intCast(comm_fd);
                    defer _ = std.os.linux.close(icomm_fd);
                    var comm_buf: [64]u8 = undefined;
                    const crc = std.os.linux.read(icomm_fd, &comm_buf, comm_buf.len);
                    if (std.os.linux.errno(crc) == .SUCCESS and crc > 0) {
                        const r: usize = @intCast(crc);
                        var comm = std.mem.trim(u8, comm_buf[0..r], " \t\r\n");

                        if (std.mem.startsWith(u8, comm, "python") or std.mem.startsWith(u8, comm, "node")) {
                            var cmd_path_buf: [64:0]u8 = undefined;
                            const cmd_path = std.fmt.bufPrintZ(&cmd_path_buf, os_paths.proc_pid_cmdline_fmt, .{pid}) catch null;
                            if (cmd_path) |cp| {
                                const cmd_fd = std.os.linux.open(cp.ptr, .{ .ACCMODE = .RDONLY }, 0);
                                if (std.os.linux.errno(cmd_fd) == .SUCCESS) {
                                    const icmd_fd: i32 = @intCast(cmd_fd);
                                    defer _ = std.os.linux.close(icmd_fd);
                                    var cmd_buf: [512]u8 = undefined;
                                    const cmrc = std.os.linux.read(icmd_fd, &cmd_buf, cmd_buf.len);
                                    if (std.os.linux.errno(cmrc) == .SUCCESS and cmrc > 0) {
                                        const cbytes: usize = @intCast(cmrc);
                                        var cmd_it = std.mem.splitScalar(u8, cmd_buf[0..cbytes], 0);
                                        _ = cmd_it.next(); // argv[0]
                                        if (cmd_it.next()) |arg1| {
                                            if (std.mem.endsWith(u8, arg1, ".py") or std.mem.endsWith(u8, arg1, ".js")) {
                                                const basename = if (std.mem.lastIndexOfScalar(u8, arg1, '/')) |slash|
                                                    arg1[slash + 1 ..]
                                                else
                                                    arg1;
                                                if (basename.len > 0) comm = basename;
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        const len = @min(comm.len, map.names[app_id].len);
                        @memcpy(map.names[app_id][0..len], comm[0..len]);
                        map.lens[app_id] = @intCast(len);
                    }
                }
            }
        }
    }
    return map;
}

/// 动态富化 sockets 文本表中的 Tag 列：将 "app_1" 富化为 "app_1(zlwebserver)"。
/// 当 proc 中无法找到对应 app_id 或 tag 为非 app_* 时保持原样。
pub fn enrichSocketsText(allocator: std.mem.Allocator, text: []const u8, map: *const AppProcMap) ![]const u8 {
    var out_buf = std.ArrayList(u8).empty;
    errdefer out_buf.deinit(allocator);

    var lines = std.mem.splitScalar(u8, text, '\n');
    var is_first = true;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (is_first) {
            is_first = false;
        } else {
            try out_buf.append(allocator, '\n');
        }
        if (line.len == 0) continue;

        const trimmed = std.mem.trimEnd(u8, line, " \t");
        const last_space = std.mem.lastIndexOfAny(u8, trimmed, " \t") orelse {
            try out_buf.appendSlice(allocator, line);
            continue;
        };
        const prefix = trimmed[0 .. last_space + 1];
        const tag = trimmed[last_space + 1 ..];

        if (std.mem.startsWith(u8, tag, "app_")) {
            const id_str = tag[4..];
            if (std.fmt.parseInt(u32, id_str, 10) catch null) |app_id| {
                if (map.getName(app_id)) |proc_name| {
                    try out_buf.appendSlice(allocator, prefix);
                    try out_buf.appendSlice(allocator, tag);
                    try out_buf.append(allocator, '(');
                    try out_buf.appendSlice(allocator, proc_name);
                    try out_buf.append(allocator, ')');
                    continue;
                }
            }
        }
        try out_buf.appendSlice(allocator, line);
    }
    return try out_buf.toOwnedSlice(allocator);
}
