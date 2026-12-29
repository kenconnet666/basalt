// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：只有一个线程，没有谁会来叫醒

pub fn os_wait_address(addr: *const u32, expect: u32, timeout_ns: ?u64) bool {
    _ = addr;
    _ = expect;
    _ = timeout_ns;
    return false;
}

pub fn os_wake_address(addr: *const u32, all: bool) void {
    _ = addr;
    _ = all;
}
