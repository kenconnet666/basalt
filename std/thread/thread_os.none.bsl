// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：只有一个线程，起不了别的

pub fn os_spawn(B: type, b: *B, stack: usize) ?usize {
    _ = B;
    _ = b;
    _ = stack;
    return null;
}

pub fn os_join(handle: usize) void {
    _ = handle;
}

pub fn os_detach(handle: usize) void {
    _ = handle;
}

pub fn os_sleep_ns(ns: u64) void {
    _ = ns;
}

pub fn os_cpu_count() usize {
    return 1;
}

pub fn os_thread_id() u64 {
    return 1;
}

pub fn os_set_name(name: []const u8) void {
    _ = name;
}
