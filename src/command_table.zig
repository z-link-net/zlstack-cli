//! 命令表与查找辅助：help/completion/dispatch 的唯一来源。
const std = @import("std");

pub const Handler = enum {
    top,
    flow,
    latency,
    pipeline,
    tx,
    drop,
    capacity,
    ss,
    diag_latency,
    diag_drop,
    diag_capacity,
    conn_stats,
    ring_depth,
    bpf_state,
    cc_stats,
    stats,
    all,
    mirror,
    dump_parse,
    doctor,
    completion,
    workers,
    io_plane,
    log_level,
    sysctl,
};

/// 帮助文本与补全里的子命令分组（标题原文只在这里出现一次）。
pub const CommandGroup = enum { panorama, deep, workflow, utility };

pub const GroupSpec = struct {
    id: CommandGroup,
    /// USAGE 里的小节标题
    title: []const u8,
};

pub const GROUPS = [_]GroupSpec{
    .{ .id = .panorama, .title = "全维度分类诊断子命令:" },
    .{ .id = .deep, .title = "增强深度诊断子命令:" },
    .{ .id = .workflow, .title = "场景化一键联合诊断工作流:" },
    .{ .id = .utility, .title = "辅助命令:" },
};

/// 子命令元信息：usage 文本、shell completion、--raw 映射与分发覆盖率测试的单一来源。
pub const CommandSpec = struct {
    /// 主名称
    name: []const u8,
    /// 别名（文档/补全中与 name 同义）
    alias: ?[]const u8 = null,
    /// --raw 模式下映射的 daemon 命令；null = 无 daemon 映射（纯客户端命令）
    raw: ?[]const u8 = null,
    /// 视图处理分支（必须在 dispatchCommand 的 switch 里有对应 arm）
    handler: Handler,
    /// USAGE 小节 / completion 分组归属
    group: CommandGroup = .panorama,
    /// 一行说明：USAGE 命令清单与 zsh completion 描述共用（唯一来源）
    summary: []const u8 = "",
    /// USAGE 中跟在名称后的参数占位（不写则只列名称）
    args_hint: []const u8 = "",
};

pub const COMMANDS = [_]CommandSpec{
    .{ .name = "top", .raw = "show all-json", .handler = .top, .summary = "全景综合看板（架构/吞吐/RSS 分流/时延/丢包）" },
    .{
        .name = "flow",
        .alias = "nic",
        .raw = "show flow",
        .handler = .flow,
        .summary = "网卡物理吞吐与 UMEM 槽位水线（RX/TX/Fill/Completion 环、EWMA 批处理）",
    },
    .{ .name = "latency", .raw = "show prometheus", .handler = .latency, .summary = "微秒级端到端处理时延分布（逐阶段分位数，源:Prometheus 直方图导出）" },
    .{ .name = "pipeline", .raw = "show pipeline-json", .handler = .pipeline, .summary = "无锁 SPSC 共享内存流水线与 Shard 多队列分流均衡" },
    .{ .name = "tx", .raw = "show tx-json", .handler = .tx, .summary = "TX 发送引擎、类型化描述符吞吐、零拷贝内存消除分析" },
    .{ .name = "drop", .raw = "show drop-json", .handler = .drop, .summary = "全链路丢包精确归因诊断树（驱动/校验/队列/路由分类）" },
    .{ .name = "capacity", .raw = "show capacity-json", .handler = .capacity, .summary = "8 级流水线阶段容量利用率与首要瓶颈分析" },
    .{
        .name = "ss",
        .raw = "show ss",
        .handler = .ss,
        .summary = "用户态监听端口与活跃套接字（支持 --limit/--state/--sort）",
    },
    .{ .name = "workers", .alias = "sw", .raw = "show workers", .handler = .workers, .summary = "Worker/Shard 分流均衡透视（偏斜与空转判定）" },
    .{ .name = "io-plane", .raw = "show io-plane", .handler = .io_plane, .summary = "IO 平面装配状态（队列 owner / flow-listener 路由 / failure_reason）" },
    .{
        .name = "stats",
        .alias = "metrics",
        .raw = "show prometheus",
        .handler = .stats,
        .summary = "Prometheus OpenMetrics 时序导出（--verify-shm 交叉对账）",
    },
    .{ .name = "all", .raw = "show stats", .handler = .all, .summary = "一键全量深度健康巡检（遍历分类视图）" },
    .{
        .name = "mirror",
        .raw = "mirror status",
        .handler = .mirror,
        .summary = "查询/开关报文镜像（状态只读回显；开关取决于 daemon 是否支持）",
        .args_hint = "[status|on|off]",
    },
    .{ .name = "dump-parse", .handler = .dump_parse, .group = .panorama, .summary = "解析离线崩溃飞行记录仪黑匣子快照", .args_hint = "<file>" },
    .{ .name = "conn-stats", .raw = "show pipeline", .handler = .conn_stats, .group = .deep, .summary = "连接生命周期统计（alloc/close/destroy/live）" },
    .{ .name = "ring-depth", .raw = "show queue", .handler = .ring_depth, .group = .deep, .summary = "环形缓冲区深度全景（硬件环 + SPSC lane + 背压判定）" },
    .{ .name = "bpf-state", .raw = "show info", .handler = .bpf_state, .group = .deep, .summary = "BPF/XDP map 挂载状态（xdp_ports / xsks_map）" },
    .{ .name = "cc-stats", .raw = "show tx", .handler = .cc_stats, .group = .deep, .summary = "拥塞控制与 TX 引擎统计（ring 背压 / UMEM 水位仲裁）" },
    .{ .name = "diag-latency", .handler = .diag_latency, .group = .workflow, .summary = "延迟突增联合定位工作流（latency → pipeline → tx）" },
    .{ .name = "diag-drop", .handler = .diag_drop, .group = .workflow, .summary = "丢包归因与定位工作流（drop → ss → capacity）" },
    .{ .name = "diag-capacity", .handler = .diag_capacity, .group = .workflow, .summary = "容量瓶颈联合定位工作流（capacity → pipeline → nic）" },
    .{ .name = "doctor", .handler = .doctor, .group = .utility, .summary = "环境与连通性自检（UDS/daemon/stats.bin/延迟文件）" },
    .{ .name = "log-level", .raw = "log set-level", .handler = .log_level, .group = .utility, .summary = "动态调整 daemon 日志级别（err|warn|info|debug）", .args_hint = "<level>" },
    .{ .name = "sysctl", .raw = "sysctl list", .handler = .sysctl, .group = .utility, .summary = "查询或动态调整运行时参数（runtime 可热改，restart_required 需重启）", .args_hint = "[get|set]" },
    .{ .name = "completion", .handler = .completion, .group = .utility, .summary = "输出 shell 自动补全脚本", .args_hint = "[bash|zsh|fish]" },
};

/// daemon 侧确实实现的命令白名单（与 zlstack `src/observability/mgmt_server.zig` 的解析分支对齐）。
/// 存在意义：`--raw` 映射与新增视图必须指向真实存在的 daemon 命令；历史上 conn-stats/cc-stats
/// 映射到不存在的 `show conn-stats`/`show cc-stats`，输出恒为 rc=2 且被错误期望固化进测试。
pub const DAEMON_COMMANDS = [_][]const u8{
    "show info",
    "show stats",
    "show trace",
    "show app-runtime",
    "show app-runtime-json",
    "show io-plane",
    "show io-plane-json",
    "show workers",
    "show sw",
    "show listeners",
    "show sockets",
    "show ss",
    "show flow",
    "show queue",
    "show batch",
    "show wakeup",
    "show drop",
    "show stage",
    "show capacity",
    "show pipeline",
    "show tx",
    "show flow-json",
    "show queue-json",
    "show batch-json",
    "show wakeup-json",
    "show drop-json",
    "show stage-json",
    "show tx-json",
    "show pipeline-json",
    "show capacity-json",
    "show all-json",
    "show lend-audit-json",
    "show lend-audit",
    "show prometheus",
    "show metrics",
    "show mirror",
    "mirror status",
    "mirror on",
    "mirror off",
    "log set-level",
    "sysctl",
    "sysctl list",
    "sysctl get",
    "sysctl set",
};

/// daemon 命令是否存在于白名单（取第一个 token 序列前缀比对，允许带参数）。
pub fn daemonCommandExists(cmd: []const u8) bool {
    for (DAEMON_COMMANDS) |known| {
        if (std.mem.eql(u8, known, cmd)) return true;
        if (std.mem.startsWith(u8, cmd, known) and cmd.len > known.len and cmd[known.len] == ' ') return true;
    }
    return false;
}

/// 按主名称或别名查找子命令。
pub fn findCommand(name: []const u8) ?CommandSpec {
    for (COMMANDS) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
        if (spec.alias) |a| {
            if (std.mem.eql(u8, a, name)) return spec;
        }
    }
    return null;
}

/// --raw 模式下该子命令对应的 daemon 命令；null = 不支持 raw。
pub fn rawCommandFor(name: []const u8) ?[]const u8 {
    const spec = findCommand(name) orelse return null;
    return spec.raw;
}

/// 子命令（主名称或别名）→ 处理分支；未注册返回 null。
pub fn handlerFor(name: []const u8) ?Handler {
    const spec = findCommand(name) orelse return null;
    return spec.handler;
}
