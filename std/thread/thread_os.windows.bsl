// 线程的系统原语（thread.bsl 用）：Windows（别的系统的在 thread_os.posix.bsl）

// 起一个线程跑 B.win_entry(b)；stack 是保留的栈（STACK_SIZE_PARAM_IS_A_RESERVATION：不整块提交）。返回 HANDLE，起不了是 null
pub fn os_spawn(B: type, b: *B, stack: usize) ?usize {
    const entry: *fn (?*anyopaque) u32 = B.win_entry;
    const h = CreateThread(null, stack, entry, b, 0x10000, null);
    if (h == null) return null;
    return #int_from_ptr(h);
}

pub fn os_join(handle: usize) void {
    _ = WaitForSingleObject(#ptr_from_int(*anyopaque, handle), 0xFFFFFFFF);
    _ = CloseHandle(#ptr_from_int(*anyopaque, handle));
}

pub fn os_detach(handle: usize) void {
    _ = CloseHandle(#ptr_from_int(*anyopaque, handle));
}

// 毫秒级（往上取整）
pub fn os_sleep_ns(ns: u64) void {
    Sleep(((ns + 999999) / 1000000) as u32);
}

// 全部处理器组的逻辑 CPU
pub fn os_cpu_count() usize {
    return GetActiveProcessorCount(0xFFFF) as usize;
}

pub fn os_thread_id() u64 {
    return GetCurrentThreadId() as u64;
}

// 线程的描述（调试器、崩溃报告里看得到）：UTF-16
pub fn os_set_name(name: []const u8) void {
    var wide: [64]u16 = undefined;
    const n = MultiByteToWideChar(65001, 0, name.ptr, name.len as i32, &wide, 63);
    if (n <= 0) return;
    wide[n as usize] = 0;
    _ = SetThreadDescription(GetCurrentThread(), &wide);
}

extern fn CreateThread(attr: ?*anyopaque, stack: usize, start: *fn (?*anyopaque) u32, param: ?*anyopaque, flags: u32, id: ?*u32) ?*anyopaque;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn Sleep(ms: u32) void;
extern fn GetActiveProcessorCount(group: u16) u32;
extern fn GetCurrentThreadId() u32;
extern fn GetCurrentThread() ?*anyopaque;
extern fn SetThreadDescription(h: ?*anyopaque, name: [*]const u16) i32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
