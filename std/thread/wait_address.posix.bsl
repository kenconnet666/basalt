// 等地址（sync.bsl 的 futex_wait / futex_wake）：Linux 的 futex、macOS 的 __ulock，都经 std.sys.posix（Windows 的在 wait_address.windows.bsl）

import std.sys.posix;

// 等 *addr 不是 expect 了（可能假醒）；null 是一直等。超时返回 false
pub fn os_wait_address(addr: *const u32, expect: u32, timeout_ns: ?u64) bool {
    return posix.wait_address(addr, expect, timeout_ns);
}

pub fn os_wake_address(addr: *const u32, all: bool) void {
    posix.wake_address(addr, all);
}
