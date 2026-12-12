//! 视图模块共享能力的稳定入口。
//!
//! 实现已按职责拆分：
//!   - query_transport.zig：UDS 查询、缓存、健康度、不可达成因
//!   - json_envelope.zig：JSON 信封、实例身份、schema 契约
//!   - view_format.zig：环容量 / Lend / SPSC 格式化
//! 本文件只做重导出与契约测试，视图调用方无需改动。

const std = @import("std");
const out = @import("../output.zig");

const query_transport = @import("query_transport.zig");
const json_envelope = @import("json_envelope.zig");
const view_format = @import("view_format.zig");
const text = @import("common_text.zig");

// ── 文本/JSON 解析与转义（common_text.zig 重新导出）──
pub const prettyPrintJson = text.prettyPrintJson;
pub const jsonEscapeCopy = text.jsonEscapeCopy;
pub const jsonEscapeAlloc = text.jsonEscapeAlloc;
pub const readFileAlloc = text.readFileAlloc;
pub const extractJsonIntOpt = text.extractJsonIntOpt;
pub const extractJsonFloatOpt = text.extractJsonFloatOpt;
pub const extractJsonInt = text.extractJsonInt;
pub const extractJsonFloat = text.extractJsonFloat;
pub const jsonOrMarker = text.jsonOrMarker;
pub const jsonSection = text.jsonSection;
pub const numOrNa = text.numOrNa;
pub const countOrNa = text.countOrNa;
pub const bytesOrNa = text.bytesOrNa;
pub const printSourcesDegradeNote = text.printSourcesDegradeNote;
pub const unavailableInto = text.unavailableInto;
pub const unavailableJsonInto = text.unavailableJsonInto;
pub const jsonStringListInto = text.jsonStringListInto;
pub const extractField = text.extractField;
pub const extractPops = text.extractPops;
pub const LaneDepth = text.LaneDepth;
pub const parseLaneQueueId = text.parseLaneQueueId;
pub const parseLanes = text.parseLanes;

// ── UDS 查询传输层 ──
pub const QueryHealth = query_transport.QueryHealth;
pub const DaemonReplyKind = query_transport.DaemonReplyKind;
pub const classifyDaemonReply = query_transport.classifyDaemonReply;
pub const queryHealth = query_transport.queryHealth;
pub const resetQueryHealth = query_transport.resetQueryHealth;
pub const queryRoundAllFailed = query_transport.queryRoundAllFailed;
pub const queryEmptyCount = query_transport.queryEmptyCount;
pub const queryNotReadyCount = query_transport.queryNotReadyCount;
pub const queryUnknownCmdCount = query_transport.queryUnknownCmdCount;
pub const queryTruncated = query_transport.queryTruncated;
pub const recordDoctorFails = query_transport.recordDoctorFails;
pub const recordViewFailure = query_transport.recordViewFailure;
pub const recordOkForTest = query_transport.recordOkForTest;
pub const enableQueryCache = query_transport.enableQueryCache;
pub const resetQueryCache = query_transport.resetQueryCache;
pub const queryUds = query_transport.queryUds;
pub const queryUdsMulti = query_transport.queryUdsMulti;
pub const warnDaemonUnreachable = query_transport.warnDaemonUnreachable;
pub const UnreachableReason = query_transport.UnreachableReason;
pub const classifyUnreachable = query_transport.classifyUnreachable;

// ── 环容量 / Lend / SPSC 格式化 ──
pub const RingCapacities = view_format.RingCapacities;
pub const ringBarSuffix = view_format.ringBarSuffix;
pub const LendTelemetry = view_format.LendTelemetry;
pub const parseLendTelemetry = view_format.parseLendTelemetry;
pub const lendModeLabel = view_format.lendModeLabel;
pub const queryRingCapacities = view_format.queryRingCapacities;
pub const renderSpscQueueSummary = view_format.renderSpscQueueSummary;
pub const jsonU64OrNull = view_format.jsonU64OrNull;
pub const jsonF64OrNull = view_format.jsonF64OrNull;
pub const jsonEscapeInto = view_format.jsonEscapeInto;

// ── JSON 信封 / 实例身份 / 契约 ──
pub const InstanceIdentity = json_envelope.InstanceIdentity;
pub const EXPECTED_MGMT_SCHEMA = json_envelope.EXPECTED_MGMT_SCHEMA;
pub const SchemaDrift = json_envelope.SchemaDrift;
pub const classifySchema = json_envelope.classifySchema;
pub const reportSchemaDrift = json_envelope.reportSchemaDrift;
pub const resetSchemaDriftReport = json_envelope.resetSchemaDriftReport;
pub const instanceIdentity = json_envelope.instanceIdentity;
pub const setInstanceSock = json_envelope.setInstanceSock;
pub const stashIdentity = json_envelope.stashIdentity;
pub const probeInstanceIdentity = json_envelope.probeInstanceIdentity;
pub const currentMilliTimestamp = json_envelope.currentMilliTimestamp;
pub const setPrettyJson = json_envelope.setPrettyJson;
pub const setSampleMode = json_envelope.setSampleMode;
pub const sampleMode = json_envelope.sampleMode;
pub const printJsonEnvelope = json_envelope.printJsonEnvelope;
pub const printJsonError = json_envelope.printJsonError;
pub const printJsonErrorStderr = json_envelope.printJsonErrorStderr;
pub const printJsonUnreachable = json_envelope.printJsonUnreachable;
pub const appendJsonStringValue = json_envelope.appendJsonStringValue;

test "queryRingCapacities: unreachable daemon yields unknown capacities (no assumed fallback)" {
    const allocator = std.testing.allocator;
    const caps = queryRingCapacities(allocator, "/tmp/nonexistent_zlstack_test_12345.sock");
    try std.testing.expect(!caps.anyKnown());
    try std.testing.expectEqual(@as(?f64, null), caps.rx);
    try std.testing.expectEqual(@as(?f64, null), caps.tx);
    try std.testing.expectEqual(@as(?f64, null), caps.fill);
    try std.testing.expectEqual(@as(?f64, null), caps.comp);
}

test "RingCapacities: pct returns null when capacity unknown" {
    const caps = RingCapacities{ .rx = 4096.0, .fill = 8192.0 };
    try std.testing.expect(caps.anyKnown());
    try std.testing.expectApproxEqAbs(@as(f64, 25.0), RingCapacities.pct(1024, caps.rx).?, 0.001);
    try std.testing.expectEqual(@as(?f64, null), RingCapacities.pct(1024, caps.tx));
    try std.testing.expectEqual(@as(?f64, null), RingCapacities.pct(1024, null));
    try std.testing.expectEqual(@as(?f64, null), RingCapacities.pct(1024, 0.0));
    try std.testing.expect(!(RingCapacities{}).anyKnown());
}

test "common: json envelope carries instance identity for provenance" {
    const testing = std.testing;
    const allocator = testing.allocator;

    setInstanceSock("/tmp/zlstack-test.sock");
    try out.beginCapture(allocator);
    printJsonEnvelope("top", "{\"a\":1}");
    const captured = out.endCapture();
    defer if (captured) |c| allocator.free(c);
    try testing.expect(captured != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, captured.?, "\r\n"), .{});
    defer parsed.deinit();
    const envelope = parsed.value.object;
    try testing.expectEqualStrings("zlstack.cli/v1", envelope.get("schema").?.string);
    // 采样模式与截断标志属于契约字段（下游据此判断快照/周期、数据是否完整）
    try testing.expectEqualStrings("instant", envelope.get("sample_mode").?.string);
    try testing.expectEqual(std.json.Value{ .bool = false }, envelope.get("truncated").?);
    const inst = envelope.get("instance").?.object;
    try testing.expectEqualStrings("/tmp/zlstack-test.sock", inst.get("sock").?.string);
    // 未探测 daemon 时不得臆造身份字段
    try testing.expectEqual(std.json.Value.null, inst.get("pid").?);
    try testing.expectEqual(std.json.Value.null, inst.get("kernel").?);
    try testing.expectEqual(std.json.Value.null, inst.get("zero_copy").?);
    // 契约字段齐备且未探测时不得谎报匹配
    try testing.expectEqual(std.json.Value.null, inst.get("daemon_version").?);
    try testing.expectEqual(std.json.Value.null, inst.get("mgmt_schema").?);
    try testing.expectEqual(std.json.Value{ .bool = false }, inst.get("schema_match").?);
    // data 原样保留
    try testing.expectEqual(@as(i64, 1), envelope.get("data").?.object.get("a").?.integer);
}

test "common: 跨仓契约：schema 分类与期望常量" {
    const testing = std.testing;

    // 与 zlstack `src/common/version.zig` 的 MGMT_SCHEMA 字面对齐（跨仓改一侧必须同步另一侧）
    try testing.expectEqualStrings("zlstack.mgmt/v1", EXPECTED_MGMT_SCHEMA);

    try testing.expectEqual(SchemaDrift.match, classifySchema(EXPECTED_MGMT_SCHEMA));
    // 旧/异 schema 不得被当作一致（否则漂移仍静默）
    try testing.expectEqual(SchemaDrift.mismatch, classifySchema("zlstack.mgmt/v2"));
    try testing.expectEqual(SchemaDrift.mismatch, classifySchema(""));
    // daemon 未下发 ≠ 一致：只能归入未声明
    try testing.expectEqual(SchemaDrift.unpublished, classifySchema(null));
}

test "common: 契约身份缓冲：stashIdentity 不静默截断" {
    const testing = std.testing;

    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("6.8.0", stashIdentity(&buf, "6.8.0").?);
    // 超出缓冲长度：返回 null，不能写入截断后的假身份
    try testing.expectEqual(@as(?[]const u8, null), stashIdentity(&buf, "6.8.0-very-long-release"));
    try testing.expectEqual(@as(?[]const u8, null), stashIdentity(&buf, ""));
}

test "common: sample mode reflects watch cadence instead of hardcoded instant" {
    const testing = std.testing;
    const allocator = testing.allocator;

    setSampleMode("watch/5s");
    defer setSampleMode("instant");

    try out.beginCapture(allocator);
    printJsonEnvelope("top", "{\"a\":1}");
    const captured = out.endCapture();
    defer if (captured) |c| allocator.free(c);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, captured.?, "\r\n"), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("watch/5s", parsed.value.object.get("sample_mode").?.string);
}

test "common: doctor FAIL 计入健康度，供退出码门禁" {
    const testing = std.testing;

    resetQueryHealth();
    recordDoctorFails(2);
    try testing.expectEqual(@as(usize, 2), queryHealth().failed);
    // ok==0 + failed>0 → 上层判 daemon 不可达(2)；ok>0 → 降级(3)
    recordOkForTest();
    try testing.expectEqual(@as(usize, 1), queryHealth().ok);
    recordDoctorFails(0); // 无 FAIL 不得污染健康度
    try testing.expectEqual(@as(usize, 2), queryHealth().failed);
    resetQueryHealth();
    try testing.expectEqual(@as(usize, 0), queryHealth().failed);
}

test "printJsonEnvelope: 非法 data 段降级为错误标记，仍输出合法 JSON" {
    const testing = std.testing;
    const allocator = testing.allocator;

    try out.beginCapture(allocator);
    printJsonEnvelope("nic", "Unknown command: show flow-json");
    const line = out.endCapture() orelse return testing.expect(false);
    defer allocator.free(line);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, line, " \t\r\n"), .{}) catch {
        std.debug.print("信封不再是合法 JSON: {s}\n", .{line});
        return testing.expect(false);
    };
    defer parsed.deinit();
    const data = parsed.value.object.get("data").?;
    try testing.expectEqualStrings("invalid_data_payload", data.object.get("error").?.string);
}

test "classifyDaemonReply: 状态横幅不是遥测，但不误伤正常数据" {
    const testing = std.testing;

    // 真实 daemon 下发文本（zlstack mgmt_server），逐字对齐
    try testing.expectEqual(DaemonReplyKind.runtime_not_ready, classifyDaemonReply("runtime not initialized; waiting for first App registration\n"));
    try testing.expectEqual(DaemonReplyKind.runtime_not_ready, classifyDaemonReply("  runtime not initialized\n"));
    try testing.expectEqual(DaemonReplyKind.unknown_command, classifyDaemonReply("Unknown command: show queue-json\n"));

    // 不得误伤：以 runtime/unknown 打头的正常遥测（区分大小写，且必须整句命中）
    try testing.expectEqual(DaemonReplyKind.telemetry, classifyDaemonReply("runtime_slots=3\nrx_packets=1\n"));
    try testing.expectEqual(DaemonReplyKind.telemetry, classifyDaemonReply("unknown_commands_seen=0\n"));
    try testing.expectEqual(DaemonReplyKind.telemetry, classifyDaemonReply("Runtime: zlstack 0.9\n"));
    try testing.expectEqual(DaemonReplyKind.telemetry, classifyDaemonReply("{\"rx_packets\":1}\n"));
    try testing.expectEqual(DaemonReplyKind.telemetry, classifyDaemonReply("Log level set to warn\n"));
}

// queryUds 必须把横幅拦在解析器之前：一旦漏过去，所有键取不到 → 全 0 渲染 → rc=0。
test "queryUds: runtime 未就绪横幅得到 null 并计入降级" {
    const uds = @import("../tests/uds_server.zig");
    const testing = std.testing;
    const allocator = testing.allocator;

    var sbuf: [96]u8 = undefined;
    const sock = try uds.testSockPath(&sbuf, "notready");
    const replies = [_]uds.Reply{.{
        .cmd = "show drop",
        .resp = "runtime not initialized; waiting for first App registration\n",
    }};
    const t = try std.Thread.spawn(.{}, uds.serve, .{ sock, &replies, @as(usize, 1) });
    defer t.join();
    var req: std.os.linux.timespec = .{ .sec = 0, .nsec = 80_000_000 };
    _ = std.os.linux.nanosleep(&req, null);

    resetQueryHealth();
    const got = queryUds(allocator, sock, "show drop");
    try testing.expectEqual(@as(?[]u8, null), got);
    try testing.expectEqual(@as(usize, 1), queryNotReadyCount());
    // 驱动退出码：本轮零成功且确有失败 → watch 会作废 socket 缓存，收尾给降级码
    try testing.expect(queryRoundAllFailed());
}

test "queryUds: 旧 daemon 的 Unknown command 同样是降级，不是数据" {
    const uds = @import("../tests/uds_server.zig");
    const testing = std.testing;
    const allocator = testing.allocator;

    var sbuf: [96]u8 = undefined;
    const sock = try uds.testSockPath(&sbuf, "unknowncmd");
    const replies = [_]uds.Reply{.{ .cmd = "show queue-json", .resp = "Unknown command: show queue-json\n" }};
    const t = try std.Thread.spawn(.{}, uds.serve, .{ sock, &replies, @as(usize, 1) });
    defer t.join();
    var req: std.os.linux.timespec = .{ .sec = 0, .nsec = 80_000_000 };
    _ = std.os.linux.nanosleep(&req, null);

    resetQueryHealth();
    try testing.expectEqual(@as(?[]u8, null), queryUds(allocator, sock, "show queue-json"));
    try testing.expectEqual(@as(usize, 1), queryUnknownCmdCount());
    try testing.expectEqual(@as(usize, 0), queryNotReadyCount());
}

test "printJsonError: 结构化错误字段可直接被脚本消费" {
    const testing = std.testing;
    const allocator = testing.allocator;

    try out.beginCapture(allocator);
    printJsonError("log-level", "usage", "invalid log level", 0, 4);
    const line = out.endCapture() orelse return testing.expect(false);
    defer allocator.free(line);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, line, " \t\r\n"), .{}) catch {
        std.debug.print("错误信封不是合法 JSON: {s}\n", .{line});
        return testing.expect(false);
    };
    defer parsed.deinit();
    const err = parsed.value.object.get("data").?.object.get("error").?.object;
    try testing.expectEqualStrings("usage", err.get("code").?.string);
    try testing.expectEqual(@as(i64, 0), err.get("errno").?.integer);
    try testing.expectEqual(@as(i64, 4), err.get("exit_code").?.integer);
}
