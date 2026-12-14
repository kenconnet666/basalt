//*
和系统打交道的底层（std.md 第 0.3 节）：POSIX 的绑定（posix.bsl）、运行时载进来的动态库（Library），
给比 std.diag.log 低的包（std.thread）报警告用的 sys.warn。
*//

import builtin;
import std.core.mem;
import std.core.c;
import std.core.io;
import std.core.fmt;

pub import .posix;

extern fn bs_write_stderr(ptr: [*]const u8, len: usize) void;
extern fn SwitchToThread() i32;
extern fn sched_yield() i32;

// 让出 CPU（让别的就绪线程先跑）：自旋等不到时用（std.heap、std.thread 的锁、thread.yield_now）
pub fn yield_cpu() void {
    if (builtin.os == .windows) {
        _ = SwitchToThread();
    } else {
        _ = sched_yield();
    }
}

const Stderr = struct {
    pub fn write(self: *Stderr, bytes: []const u8) io.Error!void {
        _ = self;
        bs_write_stderr(bytes.ptr, bytes.len);
    }
};

var stderr_state: Stderr = .{};

// 一行警告写到标准错误（“warn: …”，同 std.diag.log 的写法）：std.thread 这些比 std.diag.log 低的包用（不经日志的输出、级别）
pub inline fn warn(s: fmt.Interp) void {
    stderr_state.write("warn: ") catch {};
    #write(&stderr_state, s) catch {};
    stderr_state.write("\n") catch {};
}

// ---------------------------------------------------------------- 动态库

// 运行时载进来的动态库（Windows 的 DLL、Linux 的 .so），按名字取导出的函数：取出来的是 *fn (…) R，照 C 的调用约定调。
// 用完 deinit（卸掉以后取出来的函数指针不能再调）
pub const LibraryError = error{ not_found, invalid_path };

pub const Library = struct {
    handle: *anyopaque,

    // 载进来：给全路径最稳。Windows 给全路径时它依赖的 DLL 也先在它自己的目录里找（LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR，
    // 同 Python 的 ctypes；不然只在程序的目录、系统目录、PATH 里找），给名字时按 LoadLibraryW 的规矩找；
    // Linux 的 dlopen 带 RTLD_NOW：缺符号这时就报（依赖照 RUNPATH / LD_LIBRARY_PATH 找）
    pub fn open(path: []const u8) LibraryError!Library {
        if (path.len == 0 or path.len >= 2048) return error.invalid_path;
        if (builtin.os == .windows) {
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
            return .{ .handle = h orelse return error.not_found };
        } else {
            var z: [2048]u8 = undefined;
            for (path, 0..) |b, i| z[i] = b;
            z[path.len] = 0;
            return .{ .handle = dlopen(&z, 2) orelse return error.not_found }; // RTLD_NOW
        }
    }

    // 上一次 open 为什么失败：dlerror 的说明（缺哪个依赖的库、哪个符号）；Windows 是 GetLastError 的编号（126 是缺依赖的 DLL）。
    // 写进 buf（Windows 的），只给报错用
    pub fn open_error(buf: []u8) []const u8 {
        if (builtin.os == .windows) {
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
            for (0..n) |i| buf[head.len + i] = digits[n - 1 - i];
            return buf[0 .. head.len + n];
        } else { // 另一支不生成：Windows 上没有 dlerror
            const e = dlerror() orelse return "";
            return c.span(e);
        }
    }

    // 导出的 name：T 是函数指针的类型（*fn (…) R）；没有是 null
    pub fn symbol(self: *const Library, T: type, name: [:0]const u8) ?T {
        const p = if (builtin.os == .windows) GetProcAddress(self.handle, name.ptr) else dlsym(self.handle, name.ptr);
        if (p) |q| return q as T;
        return null;
    }

    pub fn deinit(self: *Library) void {
        if (builtin.os == .windows) {
            _ = FreeLibrary(self.handle);
        } else {
            _ = dlclose(self.handle);
        }
    }
};

extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
extern fn LoadLibraryW(name: [*]const u16) ?*anyopaque;
extern fn LoadLibraryExW(name: [*]const u16, file: ?*anyopaque, flags: u32) ?*anyopaque;
extern fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn FreeLibrary(m: *anyopaque) i32;
extern fn dlopen(name: [*]const u8, flags: i32) ?*anyopaque;
extern fn dlsym(h: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn dlclose(h: *anyopaque) i32;
extern fn dlerror() ?[*:0]const u8;
extern fn GetLastError() u32;
