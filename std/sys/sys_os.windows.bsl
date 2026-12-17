// std.sys 的系统部分（index.bsl 用）：Windows（别的系统的在 sys_os.posix.bsl）

import std.core.mem;

pub fn os_yield() void {
    _ = SwitchToThread();
}

// 载动态库：给全路径时它依赖的 DLL 也先在它自己的目录里找（LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR，同 Python 的 ctypes；
// 不然只在程序的目录、系统目录、PATH 里找），给名字时按 LoadLibraryW 的规矩找
// 拿 n 个随机字节（一次最多 1 MiB）：拿到的个数，失败是负的
pub fn os_random(buf: [*]u8, n: usize) isize {
    return if (RtlGenRandom(buf, n as u32) == 0) -1 else n as isize;
}

pub fn os_poll_one(fd: i64, events: i16, timeout_ms: i32) i32 {
    var p = WinPollFd{ .fd = fd as u64, .events, .revents = 0 };
    const r = WSAPoll(&p, 1, timeout_ms);
    if (r < 0) return -1;
    return if (r == 0) 0 else p.revents as i32;
}

const WinPollFd = struct { fd: u64, events: i16, revents: i16 }; // WSAPOLLFD（SOCKET 是 64 位）

pub fn os_lib_open(path: []const u8) !*anyopaque {
    var wide: [2048]u16 = undefined;
    const n = MultiByteToWideChar(65001, 8, path.ptr, path.len as i32, &wide, (wide.len - 1) as i32); // MB_ERR_INVALID_CHARS
    if (n <= 0) return error.invalid_path;
    wide[n as usize] = 0;
    // LoadLibrary 只认 \ 当路径的分隔（文档这么说：写 / 时不当成路径，去搜索路径里找这么个名字）
    var i: usize = 0;
    while (wide[i] != 0) : (i += 1) { // 走到结尾的 0（次数事先不知道：不向量化，第一遍 O2 就是最终的样子）
        if (wide[i] == '/') wide[i] = '\\';
    }
    const absolute = (n >= 3 and wide[1] == ':' and wide[2] == '\\') or (n >= 2 and wide[0] == '\\' and wide[1] == '\\');
    const h = if (absolute) LoadLibraryExW(&wide, null, 0x100 | 0x1000) else LoadLibraryW(&wide); // DLL_LOAD_DIR | DEFAULT_DIRS
    return h ?? return error.not_found;
}

// 上一次载失败的原因：GetLastError 的编号（126 是缺依赖的 DLL），写进 buf
pub fn os_lib_error(buf: []u8) []const u8 {
    var code = GetLastError();
    var n: usize = 0;
    var digits: [10]u8 = undefined;
    while (true) {
        digits[n] = '0' + (code % 10) as u8;
        n += 1;
        code /= 10;
        if (code == 0) break;
    }
    const head = "Windows error ";
    if (buf.len < head.len + n) return "";
    mem.copy(buf[0..head.len], head);
    for k in [0..n) { buf[head.len + k] = digits[n - 1 - k]; }
    return buf[0 .. head.len + n];
}

pub fn os_lib_program() ?*anyopaque {
    return GetModuleHandleW(null);
}

pub fn os_lib_symbol(h: *anyopaque, name: [:0]const u8) ?*anyopaque {
    return GetProcAddress(h, name.ptr);
}

pub fn os_lib_close(h: *anyopaque) void {
    _ = FreeLibrary(h);
}

extern fn SwitchToThread() i32;
@link_name("SystemFunction036") extern fn RtlGenRandom(buf: [*]u8, len: u32) u8;
extern fn WSAPoll(fds: *WinPollFd, n: u32, timeout: i32) i32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
extern fn LoadLibraryW(name: [*]const u16) ?*anyopaque;
extern fn LoadLibraryExW(name: [*]const u16, file: ?*anyopaque, flags: u32) ?*anyopaque;
extern fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn FreeLibrary(m: *anyopaque) i32;
extern fn GetModuleHandleW(name: ?[*]const u16) ?*anyopaque;
extern fn GetLastError() u32;
