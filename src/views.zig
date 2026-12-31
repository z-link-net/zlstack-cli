//! 视图模块入口。
//!
//! 本文件是 re-export 入口，将 views/ 目录下的子模块符号逐个导出。
//! main.zig 通过 `@import("views.zig")` 访问所有视图函数，无需感知内部拆分。
//!
//! 子模块组织：
//!   - common.zig:     共享工具函数（queryUds, printJsonEnvelope, readFileAlloc, extractJsonInt/Float/Field/Pops, jsonEscapeCopy）
//!   - top.zig:       全景综合看板
//!   - nic.zig:       NIC 状态
//!   - latency.zig:   延迟分析
//!   - pipeline.zig:  Pipeline 流水线
//!   - tx.zig:        TX 发送引擎
//!   - drop.zig:      丢包分析
//!   - capacity.zig:  系统容量
//!   - ss.zig:        Socket 统计
//!   - diag.zig:      智能诊断
//!   - conn_stats.zig: 连接统计
//!   - ring_depth.zig: 环形缓冲区深度
//!   - bpf_state.zig:  BPF/XDP 状态
//!   - cc_stats.zig:   拥塞控制统计
//!   - workers.zig:  Worker/Shard 分流均衡透视
//!   - io_plane.zig:   IO 平面装配状态

const std = @import("std");

// ── 共享工具函数（common.zig）──
const common = @import("views/common.zig");
pub const queryUds = common.queryUds;
pub const queryHealth = common.queryHealth;
pub const recordViewFailure = common.recordViewFailure;
pub const resetQueryHealth = common.resetQueryHealth;
pub const setSampleMode = common.setSampleMode;
pub const queryTruncated = common.queryTruncated;
pub const resetQueryCache = common.resetQueryCache;
pub const enableQueryCache = common.enableQueryCache;
pub const QueryHealth = common.QueryHealth;
pub const queryRingCapacities = common.queryRingCapacities;
pub const RingCapacities = common.RingCapacities;
pub const InstanceIdentity = common.InstanceIdentity;
pub const instanceIdentity = common.instanceIdentity;
pub const setInstanceSock = common.setInstanceSock;
pub const probeInstanceIdentity = common.probeInstanceIdentity;
pub const setPrettyJson = common.setPrettyJson;
pub const currentMilliTimestamp = common.currentMilliTimestamp;
pub const printJsonEnvelope = common.printJsonEnvelope;
pub const printJsonUnreachable = common.printJsonUnreachable;
pub const printJsonError = common.printJsonError;
pub const printJsonErrorStderr = common.printJsonErrorStderr;
pub const warnDaemonUnreachable = common.warnDaemonUnreachable;
pub const jsonEscapeCopy = common.jsonEscapeCopy;
pub const queryRoundAllFailed = common.queryRoundAllFailed;
pub const jsonEscapeAlloc = common.jsonEscapeAlloc;
pub const prettyPrintJson = common.prettyPrintJson;
pub const readFileAlloc = common.readFileAlloc;
pub const extractJsonInt = common.extractJsonInt;
pub const extractJsonFloat = common.extractJsonFloat;
pub const extractField = common.extractField;
pub const extractPops = common.extractPops;

// ── 视图渲染函数（各子模块）──
pub const renderTop = @import("views/top.zig").renderTop;
pub const renderNic = @import("views/nic.zig").renderNic;
pub const renderLatency = @import("views/latency.zig").renderLatency;
pub const resolveLatencyFile = @import("views/latency.zig").resolveLatencyFile;
pub const renderPipeline = @import("views/pipeline.zig").renderPipeline;
pub const renderTx = @import("views/tx.zig").renderTx;
pub const renderDrop = @import("views/drop.zig").renderDrop;
pub const renderCapacity = @import("views/capacity.zig").renderCapacity;
pub const renderSs = @import("views/ss.zig").renderSs;
pub const SsSelector = @import("views/ss.zig").SsSelector;
pub const SsFilterError = @import("views/ss.zig").SsFilterError;
pub const renderWorkers = @import("views/workers.zig").renderWorkers;
pub const renderIoPlane = @import("views/io_plane.zig").renderIoPlane;
pub const renderDoctor = @import("views/doctor.zig").renderDoctor;
pub const runDiagLatency = @import("views/diag.zig").runDiagLatency;
pub const runDiagDrop = @import("views/diag.zig").runDiagDrop;
pub const runDiagCapacity = @import("views/diag.zig").runDiagCapacity;
pub const renderConnStats = @import("views/conn_stats.zig").renderConnStats;
pub const renderRingDepth = @import("views/ring_depth.zig").renderRingDepth;
pub const renderBpfState = @import("views/bpf_state.zig").renderBpfState;
pub const renderCcStats = @import("views/cc_stats.zig").renderCcStats;

// ── 单元测试（重新导出所有子模块以参与 zig build test）──
test {
    _ = @import("output.zig");
    _ = @import("views/common.zig");
    _ = @import("views/common_text.zig");
    _ = @import("views/diag.zig");
    _ = @import("views/nic.zig");
    _ = @import("views/ring_depth.zig");
    _ = @import("views/top.zig");
    _ = @import("views/ss.zig");
    _ = @import("views/doctor.zig");
    _ = @import("views/latency.zig");
    _ = @import("views/pipeline.zig");
    _ = @import("views/tx.zig");
    _ = @import("views/drop.zig");
    _ = @import("views/capacity.zig");
    _ = @import("views/conn_stats.zig");
    _ = @import("views/bpf_state.zig");
    _ = @import("views/cc_stats.zig");
    _ = @import("views/workers.zig");
    _ = @import("views/io_plane.zig");
}
