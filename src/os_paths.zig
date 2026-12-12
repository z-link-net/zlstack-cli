//! zlstack-cli 的 OS/内核接口路径单一真源。
//!
//! 这些路径属于系统接口或旧 daemon 的固定产物，不是业务默认值；集中在此便于
//! 审计与后续契约化。默认 socket 路径仍由管理面契约决定，不在此硬编码。

pub const bpf_pin_dir_default = "/sys/fs/bpf/zlstack"; // allow-hardcoded: bpffs 默认 pin 目录，可由 ZLSTACK_BPF_PIN_DIR 覆盖
pub const app_runtime_fallback = "/var/run/zlstack/app-runtime"; // allow-hardcoded: 旧 daemon 本地回退路径，待管理面契约下发后移除
pub const stats_bin_fallback = "/var/run/zlstack/stats.bin"; // allow-hardcoded: 旧 daemon 统计文件回退路径
pub const proc_root = "/proc"; // allow-hardcoded: 进程枚举接口
pub const proc_pid_maps_fmt = "/proc/{d}/maps"; // allow-hardcoded: 进程映射接口
pub const proc_pid_comm_fmt = "/proc/{d}/comm"; // allow-hardcoded: 进程名接口
pub const proc_pid_cmdline_fmt = "/proc/{d}/cmdline"; // allow-hardcoded: 进程命令行接口
pub const dev_null = "/dev/null"; // allow-hardcoded: 标准空设备
pub const shm_stats = "/dev/shm/zlstack_stats"; // allow-hardcoded: 共享内存统计段约定
