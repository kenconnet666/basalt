// 线程的系统原语（thread.bsl 用）：Windows（别的系统的在 thread_os.posix.bsl）

// 起一个线程跑 B.win_entry(b)；stack 是保留的栈（STACK_SIZE_PARAM_IS_A_RESERVATION：不整块提交）。返回 HANDLE，起不了是 null
import std.sys.win32;
pub fn os_spawn(B: type, b: *B, stack: usize) ?usize {
    const entry: *fn (?*anyopaque) u32 = B.win_entry;
    const h = CreateThread(null, stack, entry, b, 0x10000, null) ?? return null;
    return #int_from_ptr(h);
}

pub fn os_join(handle: usize) void {
    _ = WaitForSingleObject(#ptr_from_int(*anyopaque, handle), 0xFFFFFFFF);
    _ = CloseHandle(#ptr_from_int(*anyopaque, handle));
}

pub fn os_detach(handle: usize) void {
    _ = CloseHandle(#ptr_from_int(*anyopaque, handle));
}

// 系统的节拍默认 15.6 毫秒，Sleep(1) 真睡十几毫秒（12-22 量到 sleep(5 ms) 睡了 12.7 ms）。短的用高精度的可等定时器（Windows 10 1803 起，
// 误差半毫秒上下，不用改全系统的节拍）；开不了、或者够长的照旧
pub fn os_sleep_ns(ns: u64) void {
    if (ns < 100_000_000 and ns != 0) {
        const t = CreateWaitableTimerExW(null, null, 2, 0x1f0003); // CREATE_WAITABLE_TIMER_HIGH_RESOLUTION、全部权限
        if (t != null) {
            defer _ = CloseHandle(t);
            const due = -(((ns + 99) / 100) as i64); // 负的是从现在起，100 纳秒一格
            if (SetWaitableTimer(t, &due, 0, null, null, 0) != 0 and WaitForSingleObject(t, 0xFFFFFFFF) == 0) return;
        }
    }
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
    const z = win32.wide_z(&wide, name) ?? return;
    _ = SetThreadDescription(GetCurrentThread(), z.ptr);
}

extern fn CreateThread(
    attr: ?*anyopaque, stack: usize, start: *fn (?*anyopaque) u32, param: ?*anyopaque, flags: u32, id: ?*u32
) ?*anyopaque;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn Sleep(ms: u32) void;
extern fn CreateWaitableTimerExW(attr: ?*anyopaque, name: ?[*]const u16, flags: u32, access: u32) ?*anyopaque;
extern fn SetWaitableTimer(
    t: ?*anyopaque, due: *const i64, period: i32, done: ?*anyopaque, arg: ?*anyopaque, wake: i32
) i32;
extern fn GetActiveProcessorCount(group: u16) u32;
extern fn GetCurrentThreadId() u32;
extern fn GetCurrentThread() ?*anyopaque;
extern fn SetThreadDescription(h: ?*anyopaque, name: [*]const u16) i32;
