//! CLI 入口与各功能模块共享的进程退出码。
pub const EXIT_OK: u8 = 0;
pub const EXIT_USAGE: u8 = 4;
pub const EXIT_DAEMON_UNREACHABLE: u8 = 2;
pub const EXIT_DEGRADED: u8 = 3;
