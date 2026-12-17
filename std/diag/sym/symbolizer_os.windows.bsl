// 符号化的系统部分（symbolizer.bsl 用）：Windows。只用 kernel32，不靠 std.io（panic 的路径上越少依赖越好）

import std.core.mem;

extern fn GetModuleHandleW(name: ?*anyopaque) ?*anyopaque;
extern fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, size: u32) u32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
extern fn CreateFileW(name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) isize;
extern fn ReadFile(h: isize, buf: [*]u8, n: u32, got: *u32, ov: ?*anyopaque) i32;
extern fn CloseHandle(h: isize) i32;
extern fn GetFileSizeEx(h: isize, size: *i64) i32;

// Windows 不使用 ELF 加载表。
pub fn os_shared_image(pc: u64, buffer: []u8) ?Mapping {
    _ = pc;
    _ = buffer;
    return null;
}

// 主程序映像在内存里的基址
pub fn os_main_base() ?u64 {
    const h = GetModuleHandleW(null);
    if (h == null) return null;
    return #int_from_ptr(h) as u64;
}

// 整个文件读进来：先问大小、一次分配好、直接读进去（以前按 64 KB 一块追加进 List，realloc + 拷贝占了读 PDB 那段的 77% 的 CPU，VTune 量的）
fn read_all(a: mem.Allocator, wpath: [*]const u16) ?[]u8 {
    const h = CreateFileW(wpath, 0x80000000, 7, null, 3, 0x80, null); // GENERIC_READ、共享读写删除、OPEN_EXISTING、NORMAL
    if (h == -1) return null;
    var size: i64 = 0;
    if (GetFileSizeEx(h, &size) == 0 or size < 0 or size > 1 << 31) { _ = CloseHandle(h); return null; };
    const total = size as usize;
    const out = mem.alloc(a, u8, total) catch { _ = CloseHandle(h); return null; };
    var at: usize = 0;
    while (at < total) {
        var got: u32 = 0;
        const want = #min(total - at, 1 << 30) as u32;
        if (ReadFile(h, out[at..].ptr, want, &got, null) == 0 or got == 0) {
            mem.free(a, out);
            _ = CloseHandle(h);
            return null;
        }
        at += got as usize;
    }
    const outcome: ?[]u8 = out;
    _ = CloseHandle(h);
    return outcome;
}

// 正在跑的这个程序的映像文件的全部字节
pub fn os_read_exe(a: mem.Allocator) ?[]u8 {
    const w = mem.alloc(a, u16, 32768) catch return null;
    const n = GetModuleFileNameW(null, w.ptr, 32768);
    if (n == 0 or n >= 32768) { mem.free(a, w); return null; };
    w[n as usize] = 0;
    const outcome: ?[]u8 = read_all(a, w.ptr);
    mem.free(a, w);
    return outcome;
}

// 一个文件（UTF-8 的路径）的全部字节
pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    const w = mem.alloc(a, u16, 32768) catch return null;
    const n = MultiByteToWideChar(65001, 0, path.ptr, path.len as i32, w.ptr, 32767);
    if (n <= 0) { mem.free(a, w); return null; };
    w[n as usize] = 0;
    const outcome: ?[]u8 = read_all(a, w.ptr);
    mem.free(a, w);
    return outcome;
}

// 可执行文件的路径（UTF-8）：只有 macOS 的符号化要它（找 .dSYM）；Windows 上用不到
pub fn os_exe_path(a: mem.Allocator) ?[]u8 {
    _ = a;
    return null;
}
