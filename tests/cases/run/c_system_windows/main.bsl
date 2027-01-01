// 模块写的头文件是系统的总头文件：它带进来的都算（CloseHandle 在 handleapi.h 里、FILETIME 在 minwindef.h 里）。
// 整数的宏照 C 用：参数、字段要 DWORD 就是 DWORD；整数转成的指针（INVALID_HANDLE_VALUE）是常量；写成数组的参数是指针。
// 2026-12-31 写进程监视器时撞见的：原来一个名字都没有，报的只是“没有这个名字”
// #only: windows
// #output: 260 1040 18 13
// #output: 261 2
// #output: it's me
// #output: registry: true
import std.core.mem;
import std.core.text;
import std.io;
import win;

fn same(x: u32) u32 { return x; }

const Message = struct { flags: u32, key: u8 = 0 };

pub fn main() void {
    const both: u32 = win.PROCESS_QUERY_INFORMATION | win.PROCESS_VM_READ;
    var m = Message{ .flags = win.WM_CLOSE, .key = win.VK_RETURN };
    m.flags |= win.WM_QUIT;
    io.println($"{same(win.MAX_PATH)} {both} {m.flags} {m.key}");
    var plain = win.MAX_PATH; // 没人要类型：是它自己的（i32）
    plain += 1;
    const which: u8 = switch (m.flags) { win.WM_CLOSE => 1, win.WM_QUIT => 2, else => 3 };
    io.println($"{plain} {which}");

    const snap = win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0);
    if (snap == win.INVALID_HANDLE_VALUE) return io.println("no snapshot");
    defer _ = win.CloseHandle(snap);
    var e: win.PROCESSENTRY32W = #zero(win.PROCESSENTRY32W);
    e.dwSize = #size_of(win.PROCESSENTRY32W) as u32;
    var more = win.Process32FirstW(snap, &e);
    while (more != 0) : (more = win.Process32NextW(snap, &e)) {
        if (e.th32ProcessID == win.GetCurrentProcessId()) io.println("it's me");
    }
    io.println($"registry: {has_windows_dir()}");
}

// 注册表：宏写的根键（转成 HKEY 的整数）就是 HKEY 类型的；LPCWSTR 收 text.to_utf16 给的，LPWSTR 的缓冲区直接给数组的地址
fn has_windows_dir() bool {
    const a = mem.c_allocator();
    const path = text.to_utf16(a, "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion");
    defer mem.free(a, path.ptr[0..path.len + 1]);
    var key: win.HKEY = null;
    if (win.RegOpenKeyExW(win.HKEY_LOCAL_MACHINE, path.ptr, 0, win.KEY_READ, &key) != win.ERROR_SUCCESS) return false;
    defer _ = win.RegCloseKey(key);
    var name: [256]u16 = undefined;
    var len: win.DWORD = name.len as u32;
    return win.RegEnumValueW(key, 0, &name, &len, null, null, null, null) == win.ERROR_SUCCESS and len != 0;
}
