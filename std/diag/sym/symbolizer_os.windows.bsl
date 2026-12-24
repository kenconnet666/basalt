// 符号化的系统部分（symbolizer.bsl 用）：Windows。只用 kernel32，不靠 std.io（panic 的路径上越少依赖越好）

import std.core.mem;
import std.sys.win32;

extern fn GetModuleHandleW(name: ?*anyopaque) ?*anyopaque;
extern fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, size: u32) u32;
extern fn CreateFileW(
    name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque
) isize;
extern fn ReadFile(h: isize, buf: [*]u8, n: u32, got: *u32, ov: ?*anyopaque) i32;
extern fn CloseHandle(h: isize) i32;
extern fn GetFileSizeEx(h: isize, size: *i64) i32;

// Windows 不使用 ELF 加载表。
pub fn os_shared_image(pc: u64, buffer: []u8) ?Mapping {
    _ = pc;
    _ = buffer;
    return null;
}

extern fn RtlPcToFileHeader(pc: usize, base: *usize) usize;

// 读自己的地址空间（unwind.Mem：调试器读的是别的进程）
fn read_self(ctx: ?*anyopaque, addr: u64, out: []u8) bool {
    _ = ctx;
    const from = #ptr_from_int([*]const u8, addr as usize);
    for *c, i in out, [0..) { c.* = from[i]; }
    return true;
}

/// 没有调试信息的地址（系统库、别人的 DLL）在哪：写成 "ntdll.dll!RtlUserThreadStart"（模块名!最近的导出函数，和调试器用同一段
/// unwind.export_name），没有导出表、离导出的函数太远的写 "模块名+0x偏移"。不在任何模块里（JIT 的代码、卸掉的库、坏地址）给 false
pub fn os_describe(a: mem.Allocator, pc: usize, out: []u8) bool {
    if (out.len == 0) return false;
    var base: usize = 0;
    if (RtlPcToFileHeader(pc, &base) == 0 or base == 0) return false;
    if (unwind.export_name(a, .{ .ctx = null, .read = read_self }, base as u64, pc as u64)) |name| {
        defer mem.free(a, name);
        out[append_text(out, 0, name)] = 0;
        return true;
    }
    var wide: [260]u16 = undefined;
    const got = GetModuleFileNameW(#ptr_from_int(*anyopaque, base), &wide, wide.len as u32) as usize;
    if (got == 0 or got >= wide.len) return false;
    var start: usize = 0; // 模块名：路径的最后一段（不是 ASCII 的字写成 ?）
    for w, i in wide[0..got], [0..) {
        if (w == '\\' or w == '/') start = i + 1;
    }
    var n: usize = 0;
    for w in wide[start..got] {
        const c = [_]u8{if (w < 128) w as u8 else '?'};
        n = append_text(out, n, &c);
    }
    n = append_text(out, n, "+");
    n = append_hex(out, n, (pc - base) as u64);
    out[n] = 0;
    return true;
}

// 主程序映像在内存里的基址
pub fn os_main_base() ?u64 {
    const h = GetModuleHandleW(null) ?? return null;
    return #int_from_ptr(h) as u64;
}

// 整个文件读进来：先问大小、一次分配好、直接读进去（以前按 64 KB 一块追加进 List，realloc + 拷贝占了读 PDB 那段的 77% 的 CPU，VTune 量的）
fn read_all(a: mem.Allocator, wpath: [*]const u16) ?[]u8 {
    const h = CreateFileW(wpath, 0x80000000, 7, null, 3, 0x80, null); // GENERIC_READ、共享读写删除、OPEN_EXISTING、NORMAL
    if (h == -1) return null;
    var size: i64 = 0;
    if (GetFileSizeEx(h, &size) == 0 or size < 0 or size > 1 << 31) { _ = CloseHandle(h); return null; };
    const total = size as usize;
    const out = mem.alloc(a, u8, total);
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
    const w = mem.alloc(a, u16, 32768);
    defer mem.free(a, w);
    const n = GetModuleFileNameW(null, w.ptr, 32768);
    if (n == 0 or n >= 32768) return null;
    w[n as usize] = 0;
    return read_all(a, w.ptr);
}

// 一个文件（UTF-8 的路径）的全部字节
pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    const w = mem.alloc(a, u16, path.len + 1);
    defer mem.free(a, w);
    const z = win32.wide_z(w, path) ?? return null;
    return read_all(a, z.ptr);
}

// 可执行文件的路径（UTF-8）：只有 macOS 的符号化要它（找 .dSYM）；Windows 上用不到
pub fn os_exe_path(a: mem.Allocator) ?[]u8 {
    _ = a;
    return null;
}
