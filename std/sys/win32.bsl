// Windows 的几样共用的（同 posix.bsl 之于 POSIX）：只给 *.windows.bsl 用，别的目标上不调就不链接

import std.core.collections.{List};
import std.core.mem;

// UTF-8 → UTF-16 写进 dest、结尾补 0（W 系列的接口要的）；放不下、不是合法的 UTF-8（MB_ERR_INVALID_CHARS）是 null。
// UTF-16 的码元不比 UTF-8 的字节多：要分配时给 s.len + 1 个总够
pub fn wide_z(dest: []u16, s: []const u8) ?[:0]u16 {
    if (dest.len == 0 or s.len > 0x7fffffff) return null;
    var n: usize = 0;
    if (s.len != 0) {
        const cap = #min(dest.len - 1, 0x7fffffff);
        const got = MultiByteToWideChar(65001, 8, s.ptr, s.len as i32, dest.ptr, cap as i32);
        if (got <= 0) return null;
        n = got as usize;
    }
    dest[n] = 0;
    return dest[0..n] as [:0]u16;
}

extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;

const NextThread = *fn (isize, isize, u32, u32, u32, *isize) i32;

// 一个进程的线程，都打开成句柄（access 是要的权限；归调用者 CloseHandle），没有权限的不在里面。照起的先后，刚起的在最后。
// ntdll 的 NtGetNextThread：没有头文件，Vista 起一直在；mingw 默认不链 ntdll，按名字取。不用 Toolhelp：它每次把全系统的线程
// 拍一遍，每取一条还映射、撤销一次内存，机器上有几千条线程时一次要 0.4 秒（2026-12-31 量的；写转储、basalt stacks 都受累）
pub fn threads_of(a: mem.Allocator, process: isize, access: u32) !List(isize) {
    const next = #bit_cast(NextThread, system_proc("ntdll.dll", "NtGetNextThread") ?? return error.system_error);
    var all = List(isize).init(a);
    var h: isize = 0;
    while (true) {
        var got: isize = 0;
        if (next(process, h, access, 0, 0, &got) != 0) return all;
        h = got;
        all.push(h);
    }
}

/// 高精度的可等定时器（Windows 10 1803 起）：系统的节拍默认 15.6 毫秒，别的办法睡 1 毫秒真要等十几毫秒；它的误差半毫秒上下，
/// 也不用改全系统的节拍。开不了是 null。用完 CloseHandle
pub fn precise_timer() ?*anyopaque {
    return CreateWaitableTimerExW(null, null, 2, 0x1f0003); // CREATE_WAITABLE_TIMER_HIGH_RESOLUTION、全部权限
}

/// 定时器从现在起 ns 纳秒以后响（再定一次就照新的）
pub fn set_timer(t: *anyopaque, ns: u64) bool {
    const due = -(((ns + 99) / 100) as i64); // 负的是从现在起，100 纳秒一格
    return SetWaitableTimer(t, &due, 0, null, null, 0) != 0;
}

/// 这个线程睡 ns 纳秒
pub fn sleep_ns(ns: u64) void {
    if (ns < 100_000_000 and ns != 0) { // 够长的差十几毫秒不要紧
        if (precise_timer()) |t| {
            defer _ = CloseHandle(t);
            if (set_timer(t, ns) and WaitForSingleObject(t, 0xFFFFFFFF) == 0) return;
        }
    }
    Sleep(#min((ns + 999999) / 1000000, 0xFFFFFFFE) as u32);
}

/// 系统库里按名字找一个函数（老系统上没有的、没写进导入库的），没有是 null
pub fn system_proc(lib: []const u8, name: [*:0]const u8) ?*anyopaque {
    var wide: [64]u16 = undefined;
    const z = wide_z(&wide, lib) ?? return null;
    return GetProcAddress(GetModuleHandleW(z.ptr) ?? return null, name);
}

extern fn Sleep(ms: u32) void;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn CreateWaitableTimerExW(attr: ?*anyopaque, name: ?[*]const u16, flags: u32, access: u32) ?*anyopaque;
extern fn SetWaitableTimer(
    t: ?*anyopaque, due: *const i64, period: i32, done: ?*anyopaque, arg: ?*anyopaque, wake: i32
) i32;
extern fn GetModuleHandleW(name: [*]const u16) ?*anyopaque;
extern fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) ?*anyopaque;
