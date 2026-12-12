//! 视图共享的文本/JSON 解析、转义与文件读取工具。
//!
//! 从 common.zig 拆出，符号与行为保持一致；由 common.zig 重新导出。

const std = @import("std");
const out = @import("../output.zig");
const format = @import("../format.zig");

/// P2 #14: 对 JSON 字符串进行美化缩进。简单实现：逐字符扫描，遇到 { [ 增加缩进，
/// 遇到 } ] 减少缩进，遇到 , 后换行。
/// P3#21: 正确处理字符串内转义引号 \"，避免在字符串值内遇到引号时错误切换状态。
pub fn prettyPrintJson(allocator: std.mem.Allocator, json: []const u8) ![]u8 {
    var pretty_buf = std.ArrayList(u8).empty;
    defer pretty_buf.deinit(allocator);
    var indent: usize = 0;
    var in_string = false;
    var prev_was_backslash = false;
    for (json) |ch| {
        if (in_string) {
            try pretty_buf.append(allocator, ch);
            if (prev_was_backslash) {
                // 前一个字符是反斜杠，当前字符是被转义的（包括 \"）
                prev_was_backslash = false;
            } else if (ch == '\\') {
                prev_was_backslash = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        switch (ch) {
            '"' => {
                try pretty_buf.append(allocator, ch);
                in_string = true;
                prev_was_backslash = false;
            },
            '{', '[' => {
                try pretty_buf.append(allocator, ch);
                indent += 1;
                try pretty_buf.append(allocator, '\n');
                for (0..indent * 2) |_| try pretty_buf.append(allocator, ' ');
            },
            '}', ']' => {
                if (indent > 0) indent -= 1;
                try pretty_buf.append(allocator, '\n');
                for (0..indent * 2) |_| try pretty_buf.append(allocator, ' ');
                try pretty_buf.append(allocator, ch);
            },
            ',' => {
                try pretty_buf.append(allocator, ch);
                try pretty_buf.append(allocator, '\n');
                for (0..indent * 2) |_| try pretty_buf.append(allocator, ' ');
            },
            ' ', '\n', '\r', '\t' => {},
            else => try pretty_buf.append(allocator, ch),
        }
    }
    return pretty_buf.toOwnedSlice(allocator);
}

/// 把 daemon 的 `show *-json` 响应规范化成可安全内嵌的 JSON 片段。
///
/// daemon 对 `*-json` 承诺返回 JSON，但 CLI 不能假定它一定兑现：旧版 daemon 不认这个
/// 变体时会回纯文本（如 "Unknown command"），一次半写还会留下残缺片段。这些内容若被
/// `{s}` 原样拼进信封，CLI 就产出非法 JSON，下游解析器只会看到整条命令失败——而故障
/// 明明只在一个子段上。因此：空 → "{}"（该段无数据）；首字符不是 `{`/`[` → 显式标记，
/// 让消费方能在 data 里定位到是哪个子段坏了。
pub fn jsonOrMarker(payload: ?[]const u8) []const u8 {
    const s = std.mem.trim(u8, payload orelse "", " \t\r\n");
    if (s.len == 0) return "{}";
    return if (isEmbeddableJson(s)) s else "{\"error\":\"daemon_response_not_json\"}";
}

/// 多源视图的 JSON 子段取值：源不可达 → `null`；源可达 → 交给 `jsonOrMarker` 校验。
///
/// 不可达不能渲染成 `{}`：空对象会被读成「daemon 说这一段没有数据」，而事实是「问不到」。
/// 机器消费方只判 `data.<字段> is null` 就能识别降级，配合 `unavailable_sources` 点名。
pub fn jsonSection(payload: ?[]const u8) []const u8 {
    return if (payload == null) "null" else jsonOrMarker(payload.?);
}

// ============================================================================
// 文本路径的「问不到 ≠ 测得 0」渲染工具（与 nic 的 intOrNa/qtyOrNa 同口径，
// 收到 common 是为了让 top/drop/tx 这些多源视图不必各自重写一遍而写法走形。
// 只往 stderr 打「数据不可信」不够：`--output report.txt` 只捕 stdout，报告里
// 就是一屏没人怀疑的 0。
// ============================================================================

/// 计数字段：源不可达 → `n/a`；源可达但键未下发 → `n/a(未下发)`；否则 `{d}`。
/// 缓冲区不够放下读数时返回 `n/a`（宁可少说一个数，不能说一个错数）。
pub fn numOrNa(dst: []u8, src: ?[]const u8, key: []const u8) []const u8 {
    const s = src orelse return "n/a";
    const v = format.parseKvIntOpt(s, key) orelse return "n/a(未下发)";
    return std.fmt.bufPrint(dst, "{d}", .{v}) catch "n/a(溢出)";
}

/// 同 numOrNa，但走 formatCount 的单位换算（1.2 K 之类），适用于带宽度的列。
pub fn countOrNa(dst: []u8, src: ?[]const u8, key: []const u8) []const u8 {
    const s = src orelse return "n/a";
    const v = format.parseKvIntOpt(s, key) orelse return "n/a(未下发)";
    return format.formatCount(dst, v);
}

/// 同 countOrNa，但走 formatBytes（字节单位换算）。
pub fn bytesOrNa(dst: []u8, src: ?[]const u8, key: []const u8) []const u8 {
    const s = src orelse return "n/a";
    const v = format.parseKvIntOpt(s, key) orelse return "n/a(未下发)";
    return format.formatBytes(dst, v);
}

/// 降级声明写到 **stdout**（与 warnDaemonUnreachable 的 stderr 告警成对）：
/// `--output`/重定向只留 stdout，缺了这行，降级读数就与实测值完全同形。
/// names/oks 同长逐对比较（oks[i] == false 才点名），全健康时一行也不打。
pub fn printSourcesDegradeNote(names: []const []const u8, oks: []const bool) void {
    var buf: [256]u8 = undefined;
    const listed = unavailableInto(&buf, names, oks);
    if (listed.len == 0) return;
    out.print("  {s}[✗] 数据源不可达: {s} —— 本节对应读数 0 是占位值，不代表实测{s}\n\n", .{
        format.ansi(.red), listed, format.ansi(.reset),
    });
}

/// 只允许完整的 JSON 对象/数组；daemon 曾返回末尾多 `}` 的 all-json。
pub fn isEmbeddableJson(s: []const u8) bool {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return false;
    return std.json.validate(std.heap.page_allocator, trimmed) catch false;
}

/// 将文本转义写入 buffer，返回写入的字节数；**放不下即返回 null**。
/// 旧实现在越界后继续累加 pos 再 `@min(pos, buf.len)`：返回的长度等于缓冲大小，
/// 内容却是被拦腰截断的字符串——调用方拿到的是「合法形状的错误数据」。
/// 处理 \\ \" \n \r \t 及 < 0x20 的控制字符（用 \uXXXX 格式，符合 JSON 规范 RFC 8259）。
pub fn jsonEscapeCopy(buf: []u8, text: []const u8) ?usize {
    var pos: usize = 0;
    const hex_chars = "0123456789abcdef";
    for (text) |ch| {
        const esc: []const u8 = switch (ch) {
            '\\' => "\\\\",
            '"' => "\\\"",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => "",
        };
        if (esc.len > 0) {
            if (pos + esc.len > buf.len) return null;
            @memcpy(buf[pos..][0..esc.len], esc);
            pos += esc.len;
            continue;
        }
        if (ch < 0x20) {
            // \t\n\r 已在上面处理，其余控制字符必须走 \uXXXX（6 字节）
            if (pos + 6 > buf.len) return null;
            buf[pos] = '\\';
            buf[pos + 1] = 'u';
            buf[pos + 2] = '0';
            buf[pos + 3] = '0';
            buf[pos + 4] = hex_chars[ch >> 4];
            buf[pos + 5] = hex_chars[ch & 0xf];
            pos += 6;
            continue;
        }
        if (pos + 1 > buf.len) return null;
        buf[pos] = ch;
        pos += 1;
    }
    return pos;
}

/// P3 #20: 动态分配的 JSON 转义函数，确保完整转义无截断。
/// 处理 \\ \" \n \r \t 及 < 0x20 的控制字符（用 \uXXXX 格式）。
/// 调用方负责 free 返回的切片。失败时返回 error.OutOfMemory。
pub fn jsonEscapeAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    // 预分配 6x 空间（最坏情况每个控制字符需要 6 字节 \uXXXX）
    const cap = text.len * 6 + 1;
    var buf = try allocator.alloc(u8, cap);
    var pos: usize = 0;
    for (text) |ch| {
        const esc: []const u8 = switch (ch) {
            '\\' => "\\\\",
            '"' => "\\\"",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => blk: {
                // P2#11: < 0x20 控制字符用 \uXXXX 转义
                const hex_chars = "0123456789abcdef";
                buf[pos] = '\\';
                buf[pos + 1] = 'u';
                buf[pos + 2] = '0';
                buf[pos + 3] = '0';
                buf[pos + 4] = hex_chars[ch >> 4];
                buf[pos + 5] = hex_chars[ch & 0xf];
                pos += 6;
                break :blk "";
            },
            else => blk: {
                buf[pos] = ch;
                pos += 1;
                break :blk "";
            },
        };
        if (esc.len > 0) {
            @memcpy(buf[pos..][0..esc.len], esc);
            pos += esc.len;
        }
    }
    // 收紧到精确长度：调用方 free 的必须是完整分配（子切片 free 属未定义行为）。
    // realloc 失败时返回原缓冲（长 cap，仍可安全 free）。
    return allocator.realloc(buf, pos) catch buf;
}

/// 读取文件内容到堆分配的 buffer。失败时返回 null。
/// P1#4: 循环 read 直到 EOF 或达到 max_bytes，避免大文件被截断。
pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
    // 路径不再限死 256 字节：旧实现对长路径（--latency-file 指向深目录）直接返回 null，
    // 表现成“文件不存在”而非“路径过长”，运维会往错误方向排查。
    const zpath = allocator.dupeZ(u8, path) catch return null;
    defer allocator.free(zpath);

    const fd = std.os.linux.open(zpath.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (std.os.linux.errno(fd) != .SUCCESS) return null;
    const ifd: i32 = @intCast(fd);
    defer _ = std.os.linux.close(ifd);

    // 常规文件预检：按文件实际大小分配缓冲，避免盲目申请 max_bytes（如 dump_parser
    // 的 64MB）再通过 realloc 截断造成的内核页表分配与 munmap 颠簸。
    // 特殊文件（/proc、FIFO 等 st.size==0）保持 max_bytes 上限缓冲。
    var alloc_size = max_bytes;
    var st = std.mem.zeroes(std.os.linux.Statx);
    if (std.os.linux.errno(std.os.linux.statx(ifd, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st)) == .SUCCESS) {
        if (st.mask.TYPE and (st.mode & std.os.linux.S.IFMT) == std.os.linux.S.IFREG and st.mask.SIZE and st.size > 0) {
            alloc_size = @min(max_bytes, @as(usize, @intCast(st.size)));
        }
    }

    const buf = allocator.alloc(u8, alloc_size) catch return null;
    var total_read: usize = 0;
    while (total_read < buf.len) {
        const rc = std.os.linux.read(ifd, buf[total_read..].ptr, buf.len - total_read);
        // read 返回 usize（错误为 2^64-|errno|），`rc < 0` 恒假：必须先过 errno 判定，
        // 否则 EAGAIN/EINTR 会被当成巨大字节数，total_read 回绕后切片越界 panic。
        const e = std.os.linux.errno(rc);
        if (e == .SUCCESS) {
            if (rc == 0) break; // 文件结束 (EOF)
            total_read += rc;
            continue;
        }
        if (e == .INTR) continue;
        if (e == .AGAIN) break; // 非阻塞对端暂无数据（如 FIFO）：返回已读部分
        allocator.free(buf);
        return null;
    }
    if (total_read == 0) {
        allocator.free(buf);
        return null;
    }
    // 必须收紧到精确长度再返回：调用方直接对返回值 allocator.free，
    // 而 free 要求 slice.len 等于原分配长度，否则是未定义行为
    //（debug allocator 会报 “Invalid free”，旧实现正是把 4096 分配当 1 字节切片交出去）。
    if (total_read < buf.len) {
        return allocator.realloc(buf, total_read) catch {
            allocator.free(buf);
            return null;
        };
    }
    return buf;
}

/// 从 JSON 文本片段中提取整数值字段；字段不存在或值不可解析时返回 null。
///
/// 与 extractJsonInt 的差别是语义而不是实现：`null` = 没观测到，`0` = 观测到 0。
/// 诊断/健康判定必须用本函数 —— 把「没采到」读成 0 会直接得出「零丢包，健康」这类
/// 比崩溃更贵的假结论（diag 旧实现正是如此）。
pub fn extractJsonIntOpt(text: []const u8, field: []const u8) ?u64 {
    if (text.len == 0) return null;
    const tok = jsonNumberToken(text, field) orelse return null;
    // 截断到小数点前（兼容 daemon 偶尔以浮点形式输出计数字段，如 "count":42.0）
    const int_end = std.mem.indexOfScalar(u8, tok, '.') orelse tok.len;
    const num_str = tok[0..int_end];
    // 计数类字段为负即视为数据异常（不可解析），不当成有效读数
    if (num_str.len == 0 or num_str[0] == '-') return null;
    return std.fmt.parseInt(u64, num_str, 10) catch null;
}

/// 从 JSON 文本片段中提取浮点值字段；字段不存在时返回 null（语义见 extractJsonIntOpt）。
pub fn extractJsonFloatOpt(text: []const u8, field: []const u8) ?f64 {
    if (text.len == 0) return null;
    const tok = jsonNumberToken(text, field) orelse return null;
    return std.fmt.parseFloat(f64, tok) catch null;
}

/// 定位 `"field":` 后的数值字面量并返回其完整文本（含小数与指数，不做截断）。
/// 截断/符号规则由调用方按目标类型决定，本函数只负责词法切片。
///
/// 只认「最浅层」的匹配。旧实现是一次 `indexOf("\"field\":")`，于是：
///  - 嵌套同名键（多个 `"count"`）命中第一个，取到的是别的对象里的值；
///  - 字符串值里出现的 `"count":7`（诊断文案、错误串）也被当成字段。
/// 扫描时维护 `{}`/`[]` 深度与字符串字面量状态，收集候选后取深度最小者（同深度取先出现者）。
/// 之所以不直接换成 `std.json.parseFromSlice`：daemon 响应在降级路径上可能夹带非 JSON
/// 前后缀，而 CLI 侧这些取值函数被要求零分配（见 AGENTS.md 数据面纪律）。
fn jsonNumberToken(text: []const u8, field: []const u8) ?[]const u8 {
    var search_buf: [64]u8 = undefined;
    if (field.len + 3 > search_buf.len) return null;
    const search = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{field}) catch return null;

    var best_at: ?usize = null;
    var best_depth: usize = std.math.maxInt(usize);
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;

    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == '"') in_string = false;
            continue;
        }
        switch (ch) {
            '{', '[' => depth += 1,
            '}', ']' => depth = if (depth > 0) depth - 1 else 0,
            '"' => {
                // 紧跟冒号才算键；命中即记录位置并跳过整段键文本（避免把键当字符串再解析一遍）
                if (i + search.len <= text.len and std.mem.eql(u8, text[i..][0..search.len], search)) {
                    if (depth < best_depth) {
                        best_depth = depth;
                        best_at = i + search.len;
                    }
                    i += search.len - 1;
                    continue;
                }
                in_string = true;
            },
            else => {},
        }
    }

    const pos = best_at orelse return null;
    const val_slice = std.mem.trim(u8, text[pos..], " \t");

    var end: usize = 0;
    while (end < val_slice.len) : (end += 1) {
        const ch = val_slice[end];
        if (ch >= '0' and ch <= '9') continue;
        if (ch == '.' or ch == 'e' or ch == 'E') continue;
        // 符号只允许出现在首位（负指数 -15 与非法串 "1-2" 因此被区分）
        if ((ch == '+' or ch == '-') and end == 0) continue;
        if (ch == '+' or ch == '-') {
            if (val_slice[end - 1] == 'e' or val_slice[end - 1] == 'E') continue;
        }
        break;
    }
    if (end == 0) return null;
    return val_slice[0..end];
}

/// 从 JSON 文本片段中提取整数值字段（缺失按 0 处理）。
/// 仅用于「0 是合法读数且缺失概率可忽略」的展示型视图；判定型代码请用 extractJsonIntOpt。
/// 例如: extractJsonInt("\"count\":42", "count") == 42
pub fn extractJsonInt(text: []const u8, field: []const u8) u64 {
    return extractJsonIntOpt(text, field) orelse 0;
}

/// 从 JSON 文本片段中提取浮点值字段（缺失按 0.0 处理，语义约束同 extractJsonInt）。
/// 例如: extractJsonFloat("\"avg\":3.14", "avg") ~= 3.14
pub fn extractJsonFloat(text: []const u8, field: []const u8) f64 {
    return extractJsonFloatOpt(text, field) orelse 0.0;
}

/// 从形如 "q0:depth=128:max=1024:pops=8192" 的 token 中提取指定 tag 后的数值。
/// 把「不可达的数据源名」拼成一行（全部可达时返回空串）。
/// 各视图都需要它：单源失败只在「全失败」时告警的话，失败字段会以 0 出现在输出里。
pub fn unavailableInto(buf: []u8, names: []const []const u8, oks: []const bool) []const u8 {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < names.len and i < oks.len) : (i += 1) {
        if (oks[i]) continue;
        const sep: []const u8 = if (pos == 0) "" else ", ";
        const seg = std.fmt.bufPrint(buf[pos..], "{s}{s}", .{ sep, names[i] }) catch break;
        pos += seg.len;
    }
    return buf[0..pos];
}

/// JSON 数组形态：`"show stats", "show drop"`（放进 `[...]` 里）。
pub fn unavailableJsonInto(buf: []u8, names: []const []const u8, oks: []const bool) []const u8 {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < names.len and i < oks.len) : (i += 1) {
        if (oks[i]) continue;
        const sep: []const u8 = if (pos == 0) "" else ", ";
        const seg = std.fmt.bufPrint(buf[pos..], "{s}\"{s}\"", .{ sep, names[i] }) catch break;
        pos += seg.len;
    }
    return buf[0..pos];
}

/// 把 "a,b,c" 形式的清单转成 JSON 数组体 `"a","b","c"`（无分配，就地转写）。
/// 每个调用点自带独立缓冲，避免与同一条 print 里的其他片段别名。
pub fn jsonStringListInto(buf: []u8, list: []const u8) []const u8 {
    if (list.len == 0) return "";
    var pos: usize = 0;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |item| {
        const need = item.len + 3;
        if (pos + need > buf.len) break;
        buf[pos] = '"';
        pos += 1;
        @memcpy(buf[pos..][0..item.len], item);
        pos += item.len;
        buf[pos] = '"';
        pos += 1;
        buf[pos] = ',';
        pos += 1;
    }
    if (pos > 0) pos -= 1; // 去掉尾随逗号
    return buf[0..pos];
}

pub fn extractField(token: []const u8, tag: []const u8) u64 {
    if (std.mem.indexOf(u8, token, tag)) |idx| {
        const val_str = token[idx + tag.len ..];
        var end: usize = 0;
        while (end < val_str.len and ((val_str[end] >= '0' and val_str[end] <= '9'))) : (end += 1) {}
        return std.fmt.parseInt(u64, val_str[0..end], 10) catch 0;
    }
    return 0;
}

/// 从 token 中提取 ":pops=" 后的数值（extractField 的便捷封装）。
pub fn extractPops(token: []const u8) u64 {
    return extractField(token, ":pops=");
}

/// app-runtime `SPSC_LANES=` 的一条 lane。
/// daemon 格式：`q<queue_id>:depth=<d>:max=<m>:pops=<p>`，lane 之间以 `,` 分隔。
pub const LaneDepth = struct {
    /// 真实 RSS 队列号（token 前缀 `q<id>`）；解析不到时回落为 lane 序号。
    queue: u32 = 0,
    depth: u64 = 0,
    max: u64 = 0,
    pops: u64 = 0,

    /// max 未知（0）时返回 null：不猜百分比，更不能猜成 0%。
    pub fn occupancyPct(self: LaneDepth) ?f64 {
        if (self.max == 0) return null;
        return @as(f64, @floatFromInt(self.depth)) * 100.0 / @as(f64, @floatFromInt(self.max));
    }
};

/// 解析 lane token 前缀里的队列号：`q12:depth=...` → 12。
pub fn parseLaneQueueId(token: []const u8) ?u32 {
    if (token.len < 3 or token[0] != 'q') return null;
    const colon = std.mem.indexOfScalar(u8, token, ':') orelse return null;
    return std.fmt.parseInt(u32, token[1..colon], 10) catch null;
}

/// 从 app-runtime 文本解析 lane 列表（纯函数：ring-depth 文本与 JSON 分支共用）。
/// 找不到 marker 返回**空切片**——「没有 lane 数据」与「lane 深度全为 0」必须能区分。
pub fn parseLanes(allocator: std.mem.Allocator, content: []const u8) ![]LaneDepth {
    const marker = "SPSC_LANES=";
    const start = std.mem.indexOf(u8, content, marker) orelse return allocator.alloc(LaneDepth, 0);
    const slice = content[start + marker.len ..];
    const end = std.mem.indexOfScalar(u8, slice, ' ') orelse slice.len;

    var list = std.ArrayList(LaneDepth).empty;
    errdefer list.deinit(allocator);
    var lane_idx: u32 = 0;
    var it = std.mem.tokenizeScalar(u8, slice[0..end], ',');
    while (it.next()) |token| : (lane_idx += 1) {
        try list.append(allocator, .{
            .queue = parseLaneQueueId(token) orelse lane_idx,
            .depth = extractField(token, ":depth="),
            .max = extractField(token, ":max="),
            .pops = extractField(token, ":pops="),
        });
    }
    return list.toOwnedSlice(allocator);
}

test "common: extractJson 只认最浅层键——嵌套同名键与串内文本都不抢答" {
    const testing = std.testing;
    // 嵌套里先出现 count=9：旧实现 indexOf 命中前者，读的是另一个对象的值
    try testing.expectEqual(@as(?u64, 42), extractJsonIntOpt("{\"meta\":{\"count\":9},\"count\":42}", "count"));
    // 只有嵌套命中时仍取值（最浅的那个），不因加固而变成读不到
    try testing.expectEqual(@as(?u64, 7), extractJsonIntOpt("{\"lanes\":[{\"count\":7}]}", "count"));
    // 字符串值里出现的 "count":9 不是字段
    try testing.expectEqual(@as(?u64, 5), extractJsonIntOpt("{\"msg\":\"旧口径 \\\"count\\\":9 已废弃\",\"count\":5}", "count"));
    // 转义引号不得提前结束字符串状态机（否则后续键的深度会被算错）
    try testing.expectEqual(@as(?u64, 1), extractJsonIntOpt("{\"a\":\"\\\"\",\"count\":1}", "count"));
    // 同深度多次出现取先出现者：与旧行为一致，不额外制造惊喜
    try testing.expectEqual(@as(?u64, 3), extractJsonIntOpt("{\"count\":3,\"count\":4}", "count"));
}

test "common: extractJson*Opt 区分「没采到」与「采到 0」" {
    const testing = std.testing;
    const sample = "{\"a\":0,\"b\":7,\"c\":42.9,\"d\":[1,2]}";
    try testing.expectEqual(@as(?u64, 0), extractJsonIntOpt(sample, "a"));
    try testing.expectEqual(@as(?u64, 7), extractJsonIntOpt(sample, "b"));
    try testing.expectEqual(@as(?u64, 42), extractJsonIntOpt(sample, "c")); // 计数字段容忍浮点写法
    try testing.expectEqual(@as(?u64, null), extractJsonIntOpt(sample, "zz"));
    try testing.expectEqual(@as(?u64, null), extractJsonIntOpt("", "a"));
    try testing.expectApproxEqAbs(@as(f64, 42.9), extractJsonFloatOpt(sample, "c").?, 0.001);
    try testing.expectEqual(@as(?f64, null), extractJsonFloatOpt(sample, "nope"));
    // 负值：float 合法、计数非法
    const neg = "{\"p99_us\":-1.5,\"drop_total\":-3}";
    try testing.expectApproxEqAbs(@as(f64, -1.5), extractJsonFloatOpt(neg, "p99_us").?, 0.001);
    try testing.expectEqual(@as(?u64, null), extractJsonIntOpt(neg, "drop_total"));
    // 指数写法不属于计数字段口径：只保证不被折成 0
    try testing.expectEqual(@as(?u64, null), extractJsonIntOpt("{\"n\":1e3}", "n"));
    // 兼容层保持旧语义：缺失 → 0
    try testing.expectEqual(@as(u64, 0), extractJsonInt(sample, "nope"));
    try testing.expectEqual(@as(f64, 0.0), extractJsonFloat(sample, "nope"));
}

test "common: unavailableInto 只列不可达源，且 JSON 形态带引号" {
    const testing = std.testing;
    var buf: [128]u8 = undefined;
    const names = [_][]const u8{ "a", "b", "c" };
    try testing.expectEqualStrings("", unavailableInto(&buf, &names, &.{ true, true, true }));
    try testing.expectEqualStrings("b", unavailableInto(&buf, &names, &.{ true, false, true }));
    try testing.expectEqualStrings("a, c", unavailableInto(&buf, &names, &.{ false, true, false }));
    try testing.expectEqualStrings("\"b\", \"c\"", unavailableJsonInto(&buf, &names, &.{ true, false, false }));
    // names/oks 长度不一致：按短的一方处理（越界读取比漏报更糟）
    try testing.expectEqualStrings("a", unavailableInto(&buf, &names, &.{false}));
}

test "common: jsonStringListInto 把逗号清单转成 JSON 数组体" {
    const testing = std.testing;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", jsonStringListInto(&buf, ""));
    try testing.expectEqualStrings("\"a\"", jsonStringListInto(&buf, "a"));
    try testing.expectEqualStrings("\"a\",\"b\",\"c\"", jsonStringListInto(&buf, "a,b,c"));
    // 缓冲不足：保留已写完整的 token，不产生半个条目。
    var small: [8]u8 = undefined;
    try testing.expectEqualStrings("\"abc\"", jsonStringListInto(&small, "abc,defgh"));
}

test "common: extractJsonInt" {
    const item = "\"count\":42,\"avg\":3.14";
    try std.testing.expectEqual(@as(u64, 42), extractJsonInt(item, "count"));
    try std.testing.expectEqual(@as(u64, 0), extractJsonInt(item, "nonexistent"));
    try std.testing.expectEqual(@as(u64, 0), extractJsonInt("", "count"));
}

test "common: extractJsonFloat" {
    const item = "\"avg\":3.14,\"p99\":99.5";
    try std.testing.expectApproxEqAbs(@as(f64, 3.14), extractJsonFloat(item, "avg"), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 99.5), extractJsonFloat(item, "p99"), 0.001);
    try std.testing.expectEqual(@as(f64, 0.0), extractJsonFloat(item, "nonexistent"));
}

test "common: extractField and extractPops" {
    const token = "q0:depth=128:max=1024:pops=8192";
    try std.testing.expectEqual(@as(u64, 128), extractField(token, ":depth="));
    try std.testing.expectEqual(@as(u64, 1024), extractField(token, ":max="));
    try std.testing.expectEqual(@as(u64, 8192), extractPops(token));
    try std.testing.expectEqual(@as(u64, 0), extractField(token, ":nonexistent="));
    try std.testing.expectEqual(@as(u64, 0), extractField("", ":depth="));
}

test "common: jsonEscapeCopy 放不下即返回 null（不返回被截断的长度）" {
    const testing = std.testing;
    var small: [8]u8 = undefined;
    // "hello\nworld" 需要 5+2+5=12 字节 > 8 → 必须判定为失败
    try testing.expectEqual(@as(?usize, null), jsonEscapeCopy(&small, "hello\nworld"));
    // 恰好放得下：返回精确长度
    var exact: [12]u8 = undefined;
    const n = jsonEscapeCopy(&exact, "hello\nworld") orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(usize, 12), n);
    try testing.expectEqualStrings("hello\\nworld", exact[0..n]);
}

test "common: jsonEscapeCopy basic escaping" {
    var buf: [256]u8 = undefined;
    const n = jsonEscapeCopy(&buf, "hello\n\"world\"\\tab") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("hello\\n\\\"world\\\"\\\\tab", buf[0..n]);

    // 空输入：返回 0（不是 null）
    try std.testing.expectEqual(@as(?usize, 0), jsonEscapeCopy(&buf, ""));

    // 无特殊字符
    const n3 = jsonEscapeCopy(&buf, "plain text") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("plain text", buf[0..n3]);
}

test "P3#21: prettyPrintJson handles escaped quotes in strings" {
    const allocator = std.testing.allocator;
    // 字符串值内包含转义引号 \"
    const input = "{\"key\":\"val\\\"ue\"}";
    const result = try prettyPrintJson(allocator, input);
    defer allocator.free(result);
    // 应正确识别转义引号，不在字符串中间退出
    try std.testing.expect(std.mem.indexOf(u8, result, "\"val\\\"ue\"") != null);
    // 应包含缩进
    try std.testing.expect(std.mem.indexOf(u8, result, "\n  ") != null);
}

test "readFileAlloc: 长路径（>256 字节）不再被当成“文件不存在”" {
    const testing = std.testing;

    // 旧实现用 [256:0]u8 固定栈缓冲并 `if (path.len >= 256) return null;`，
    // 深目录下的 latency / stats 文件会被静默报成“不存在”，排查方向全错。
    const seg = "z" ** 63;
    const d1 = "/tmp/" ++ seg;
    const d2 = d1 ++ "/" ++ seg;
    const d3 = d2 ++ "/" ++ seg;
    const d4 = d3 ++ "/" ++ seg;
    const fpath = d4 ++ "/lat.txt";
    try testing.expect(fpath.len > 256);

    inline for (.{ d1, d2, d3, d4 }) |d| {
        const e = std.os.linux.errno(std.os.linux.mkdir(d, 0o755));
        if (e != .SUCCESS and e != .EXIST) {
            std.debug.print("mkdir 失败: {any}\n", .{e});
            return testing.expect(false);
        }
    }
    defer _ = std.os.linux.rmdir(d4);
    defer _ = std.os.linux.rmdir(d3);
    defer _ = std.os.linux.rmdir(d2);
    defer _ = std.os.linux.rmdir(d1);

    const wfd = std.os.linux.open(fpath, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (std.os.linux.errno(wfd) != .SUCCESS) {
        std.debug.print("测试文件创建失败: {any}\n", .{std.os.linux.errno(wfd)});
        return testing.expect(false);
    }
    const ifd: i32 = @intCast(wfd);
    _ = std.os.linux.write(ifd, "q", 1);
    _ = std.os.linux.close(ifd);
    defer _ = std.os.linux.unlink(fpath);

    const got = readFileAlloc(testing.allocator, fpath, 4096) orelse {
        std.debug.print("长路径读取失败（len={d}）\n", .{fpath.len});
        return testing.expect(false);
    };
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("q", got);
}

test "jsonOrMarker: 非 JSON 的 daemon 响应不得拼进信封" {
    const testing = std.testing;

    // 兑现承诺的响应原样通过（含数组顶层，daemon 的 *-json 确实有数组载荷）
    try testing.expectEqualStrings("{\"a\":1}", jsonOrMarker("{\"a\":1}\n"));
    try testing.expectEqualStrings("[1,2]", jsonOrMarker(" [1,2] "));
    // 缺席 = 该段无数据，不能留空让信封出现 "data":,
    try testing.expectEqualStrings("{}", jsonOrMarker(null));
    try testing.expectEqualStrings("{}", jsonOrMarker("  \r\n"));
    // 旧版 daemon 不认 `*-json`，回的是纯文本：必须换成显式标记，而不是产出非法 JSON
    try testing.expectEqualStrings("{\"error\":\"daemon_response_not_json\"}", jsonOrMarker("Unknown command: show flow-json\n"));
    try testing.expectEqualStrings("{\"error\":\"daemon_response_not_json\"}", jsonOrMarker("rx_packets=1000\n"));
}

test "jsonSection: 源不可达是 null，不是空对象" {
    const testing = std.testing;

    try testing.expectEqualStrings("null", jsonSection(null));
    // 可达但空响应：仍按「无数据」处理（源是通的，只是这次没内容）
    try testing.expectEqualStrings("{}", jsonSection("  \r\n"));
    try testing.expectEqualStrings("{\"a\":1}", jsonSection("{\"a\":1}"));
    try testing.expectEqualStrings("{\"error\":\"daemon_response_not_json\"}", jsonSection("rx_packets=1\n"));
}

test "numOrNa/countOrNa: 源不可达与键未下发不得伪造成 0" {
    const testing = std.testing;
    var buf: [32]u8 = undefined;

    try testing.expectEqualStrings("n/a", numOrNa(&buf, null, "rx_drop"));
    try testing.expectEqualStrings("n/a(未下发)", numOrNa(&buf, "other=1\n", "rx_drop"));
    try testing.expectEqualStrings("0", numOrNa(&buf, "rx_drop=0\n", "rx_drop"));
    try testing.expectEqualStrings("7", numOrNa(&buf, "rx_drop=7\n", "rx_drop"));
    // 键存在但值非法：宁可报 n/a，也不能报 0
    try testing.expectEqualStrings("n/a(未下发)", numOrNa(&buf, "rx_drop=abc\n", "rx_drop"));
    try testing.expectEqualStrings("n/a", countOrNa(&buf, null, "rx_packets"));
    try testing.expectEqualStrings("n/a", bytesOrNa(&buf, null, "rx_bytes"));
    // 可读键仍走单位换算（不回退成裸数字）
    try testing.expect(std.mem.indexOf(u8, countOrNa(&buf, "rx_packets=1500\n", "rx_packets"), "1") != null);
}
