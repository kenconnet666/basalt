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
    const ntdll = [_]u16{ 'n', 't', 'd', 'l', 'l', 0 };
    const p = GetProcAddress(GetModuleHandleW(&ntdll) ?? return error.system_error, "NtGetNextThread")
        ?? return error.system_error;
    const next = #bit_cast(NextThread, p);
    var all = List(isize).init(a);
    var h: isize = 0;
    while (true) {
        var got: isize = 0;
        if (next(process, h, access, 0, 0, &got) != 0) return all;
        h = got;
        all.push(h);
    }
}

extern fn GetModuleHandleW(name: [*]const u16) ?*anyopaque;
extern fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) ?*anyopaque;
