// 等地址（sync.bsl 的 futex_wait / futex_wake）：Windows 的 WaitOnAddress（别的系统的在 wait_address.posix.bsl）

// 等 *addr 不是 expect 了（可能假醒）；毫秒级（往上取整），null 是一直等。超时返回 false
pub fn os_wait_address(addr: *const u32, expect: u32, timeout_ns: ?u64) bool {
    var e = expect;
    var ms: u32 = 0xFFFFFFFF; // INFINITE
    if (timeout_ns != null) ms = #min((timeout_ns + 999999) / 1000000, 0xFFFFFFFE) as u32;
    return WaitOnAddress(addr, &e, 4, ms) != 0;
}

pub fn os_wake_address(addr: *const u32, all: bool) void {
    if (all) WakeByAddressAll(addr) else WakeByAddressSingle(addr);
}

extern fn WaitOnAddress(addr: *const u32, compare: *const u32, size: usize, ms: u32) i32;
extern fn WakeByAddressSingle(addr: *const u32) void;
extern fn WakeByAddressAll(addr: *const u32) void;
