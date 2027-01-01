//*
和系统打交道的底层（std.md 第 0.3 节）：POSIX 的绑定（posix.bsl）、运行时载进来的动态库（Library），
给比 std.diag.log 低的包（std.thread）报警告用的 sys.warn。
*//

import std.core.fmt;
import builtin;

pub import .posix;
pub import .win32; // 只给 *.windows.bsl 用
pub import .pages.{page_size}; // 一页多少字节
pub import .signals; // 只给 POSIX 那一支用

extern fn bs_write_stderr(ptr: [*]const u8, len: usize) void;

// 让出 CPU（让别的就绪线程先跑）：自旋等不到时用（std.heap、std.thread 的锁、thread.yield_now）。
// 按系统的实现在 sys_os.windows.bsl / sys_os.posix.bsl（os_ 开头的，build.md 第 1 节的按目标挑实现）
pub fn yield_cpu() void {
    os_yield();
}

// 操作系统的密码学安全的随机数填满 buf：Windows 的 RtlGenRandom，别的系统经 posix.random（Linux / 安卓的 getrandom、
// macOS 的 getentropy）。拿不到就停：没有随机数什么都不安全
pub fn random_bytes(buf: []u8) void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = #min(buf.len - done, 1 << 20);
        const got = os_random(buf.ptr + done, n);
        if (got < 0) #panic("sys.random_bytes: the system's random numbers failed");
        done += got as usize; // 被信号打断时是 0：再来
    }
}

// 等一个套接字 / fd 可读可写（events 同 poll 的 POLLIN / POLLOUT 这些，超时 timeout_ms，-1 一直等），返回发生了的 events
// （0 是超时，负的是出错）；被信号打断时接着等。阻塞调用的线程：协程里经 io.run_blocking 交给常驻线程
pub fn poll_one(fd: i64, events: i16, timeout_ms: i32) i32 {
    return os_poll_one(fd, events, timeout_ms);
}

// 等一个套接字 / fd 可读（对方关了、出错也算：读的时候就知道），同 poll_one
pub fn wait_readable(fd: i64, timeout_ms: i32) i32 {
    return os_poll_one(fd, os_poll_in, timeout_ms);
}

// 等一个套接字 / fd 可写（不等的 connect 有结果了也算，成没成看它攒着的错），同 poll_one
pub fn wait_writable(fd: i64, timeout_ms: i32) i32 {
    return os_poll_one(fd, os_poll_out, timeout_ms);
}

const Stderr = struct {
    pub fn write(self: *Stderr, bytes: []const u8) !void {
        _ = self;
        bs_write_stderr(bytes.ptr, bytes.len);
    }
};

var stderr_state: Stderr = .{};

// 一行警告写到标准错误（“warn: …”，同 std.diag.log 的写法）：std.thread 这些比 std.diag.log 低的包用（不经日志的输出、级别）
pub fn warn(s: fmt.Interp) void {
    stderr_state.write("warn: ") catch {};
    #write(&stderr_state, s) catch {};
    stderr_state.write("\n") catch {};
}

// ---------------------------------------------------------------- 动态库

// 运行时载进来的动态库（Windows 的 DLL、Linux 的 .so），按名字取导出的函数：取出来的是 *fn (…) R，照 C 的调用约定调。
// 用完 deinit（卸掉以后取出来的函数指针不能再调）

pub const Library = struct {
    handle: *anyopaque,

    /// 这个系统上动态库的文件名结尾：在插件的文件夹里挑文件用（.dll、.so、.dylib）
    @also_called("extension", "ext", "file_ext")
    pub const suffix: []const u8 = switch (builtin.os) { .windows => ".dll", .macos => ".dylib", else => ".so" };

    // 载进来：给全路径最稳。Windows 给全路径时它依赖的 DLL 也先在它自己的目录里找（LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR，
    // 同 Python 的 ctypes；不然只在程序的目录、系统目录、PATH 里找），给名字时按 LoadLibraryW 的规矩找；
    // Linux 的 dlopen 带 RTLD_NOW：缺符号这时就报（依赖照 RUNPATH / LD_LIBRARY_PATH 找）
    pub fn open(path: []const u8) !Library {
        if (path.len == 0 or path.len >= 2048) return error.invalid_path;
        return .{ .handle = try os_lib_open(path) };
    }

    // 程序自己：链接时导出的符号（Linux 上也找它载进来的库）。不用 deinit
    pub fn program() !Library {
        return .{ .handle = os_lib_program() ?? return error.not_found };
    }

    // 上一次 open 为什么失败：dlerror 的说明（缺哪个依赖的库、哪个符号）；Windows 是 GetLastError 的编号（126 是缺依赖的 DLL）。
    // 写进 buf（Windows 的），只给报错用
    pub fn open_error(buf: []u8) []const u8 {
        return os_lib_error(buf);
    }

    // 导出的 name：T 是函数指针的类型（*fn (…) R）；没有是 null
    @inline(.always)
    pub fn symbol(self: *const Library, T: type, name: [:0]const u8) ?T {
        if (os_lib_symbol(self.handle, name)) |q| return q as T;
        return null;
    }

    // 必须有的函数：库里没有就是 missing_symbol
    pub fn require(self: *const Library, T: type, name: [:0]const u8) !T {
        const p = self.symbol(T, name);
        if (p == null) return error.missing_symbol;
        return p;
    }

    pub fn deinit(self: *Library) void {
        os_lib_close(self.handle);
    }
};
