//*
POSIX 系统（Linux、macOS）上两边不一样的那几样收在一处（2026-12-13 移植 macOS 时自己定的：std 别的模块只调这里，不各写一份 Linux 的）：
取 errno 和要比的几个 errno 的值、open / socket 的标志、AT_FDCWD、时钟和 sysconf 的编号、等一个地址（Linux 的 futex、macOS 的 __ulock）、
带 CLOEXEC 的管道 / 套接字、按偏移读写。数值照两边的系统头文件（Linux 的 asm-generic 和 x86、macOS 的 <sys/errno.h> / <sys/fcntl.h>……）。
条件都是编译期就知道的 if：另一个系统的那支不查、不生成，它的外部函数也不会被引用。Windows 不用这里——但这些函数被别的模块调到时是外部可见的、
链接时去不掉，所以每个都写成三支（macOS、Linux 和安卓、别的），别的系统（Windows）上那支什么外部函数都不引用。
*//

import builtin;
import std.core.c;

pub const darwin = builtin.os == .macos;
// 安卓：Linux 内核（系统调用、布局同 Linux）+ Bionic 的 C 库（errno 是 __errno()）
pub const bionic = builtin.os == .android;
// Linux 的内核（含安卓）：系统调用、布局照 Linux
const linux = builtin.os == .linux or bionic;

// ---------------------------------------------------------------- errno

fn errno_ptr() *i32 {
    if (darwin) return __error();
    if (bionic) return __errno();
    return __errno_location();
}

pub fn errno() i32 {
    if (darwin or linux) return errno_ptr().*;
    return 0;
}

extern fn __errno_location() *i32;
extern fn __error() *i32;
extern fn __errno() *i32;

// MIPS 的 Linux：很多常量照 IRIX 的数（errno 的后一半、open 的标志、mmap 的标志、套接字的类型和选项、几个信号），和别的架构的不一样
pub const mips = builtin.arch == "mips64el";

// mmap 的标志：私有、匿名、不预留交换（Linux 的 MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE 是 0x4022；macOS 的匿名是 0x1000，
// 没有 MAP_NORESERVE——以前写死 Linux 的数，macOS 上 mmap 失败、Gpa 什么都要不到；MIPS 的匿名是 0x800、不预留是 0x400）
pub const map_private_anon: i32 = if (darwin) 0x1002 else if (mips) 0xC02 else 0x4022;
// MAP_SHARED | MAP_POPULATE（io_uring 的环，只有 Linux）
pub const map_shared_populate: i32 = if (mips) 0x10001 else 0x8001;

pub const eperm: i32 = 1;
pub const enoent: i32 = 2;
pub const eintr: i32 = 4;
pub const enomem: i32 = 12;
pub const eacces: i32 = 13;
pub const eexist: i32 = 17;
pub const enotdir: i32 = 20;
pub const eisdir: i32 = 21;
pub const einval: i32 = 22;
pub const enfile: i32 = 23;
pub const emfile: i32 = 24;
pub const enospc: i32 = 28;
pub const epipe: i32 = 32;
pub const eagain: i32 = if (darwin) 35 else 11;
pub const enametoolong: i32 = if (darwin) 63 else if (mips) 78 else 36;
pub const enotempty: i32 = if (darwin) 66 else if (mips) 93 else 39;
pub const eaddrinuse: i32 = if (darwin) 48 else if (mips) 125 else 98;
pub const eaddrnotavail: i32 = if (darwin) 49 else if (mips) 126 else 99;
pub const enetunreach: i32 = if (darwin) 51 else if (mips) 128 else 101;
pub const econnaborted: i32 = if (darwin) 53 else if (mips) 130 else 103;
pub const econnreset: i32 = if (darwin) 54 else if (mips) 131 else 104;
pub const enobufs: i32 = if (darwin) 55 else if (mips) 132 else 105;
pub const etimedout: i32 = if (darwin) 60 else if (mips) 145 else 110;
pub const econnrefused: i32 = if (darwin) 61 else if (mips) 146 else 111;
pub const ehostunreach: i32 = if (darwin) 65 else if (mips) 148 else 113;
pub const einprogress: i32 = if (darwin) 36 else if (mips) 150 else 115;

// ---------------------------------------------------------------- 文件

pub const o_creat: i32 = if (darwin) 0x200 else if (mips) 0x100 else 0x40;
pub const o_excl: i32 = if (darwin) 0x800 else if (mips) 0x400 else 0x80;
pub const o_trunc: i32 = if (darwin) 0x400 else 0x200;
pub const o_append: i32 = if (darwin or mips) 0x8 else 0x400;
pub const o_cloexec: i32 = if (darwin) 0x1000000 else 0x80000;

// 标准库的文件偏移一律 64 位。32 位 glibc 要用同一组大文件接口（尤其是打开时要有 O_LARGEFILE）。
// 64 位和 musl 的默认 off_t 已是 64 位，musl 不保证还导出带 64 后缀的符号。
// 先按指针宽度裁剪，发布的 64 位种子还不认识 builtin.libc。
const glibc32 = if (#size_of(usize) == 4 and builtin.os == .linux) builtin.libc == "glibc" else false;

// 目录流由 C 库缓冲，名字借用到下次读取或关闭。保留运行时原来的四个链接名。
pub const dir_open = bs_dir_open;
pub const dir_next = bs_dir_next;
pub const dir_close = bs_dir_close;
pub const touch_path = bs_touch_path;

export fn bs_dir_open(path: [*:0]const u8) ?*anyopaque {
    if (darwin or linux) return opendir(path);
    return null;
}

export fn bs_dir_next(dir: *anyopaque, is_dir: *i32) ?[*:0]const u8 {
    if (darwin or linux) {
        // readdir 在正常结束时不改 errno。上次调用之后的分配、文件操作可能留有错误。
        errno_ptr().* = 0;
        const entry = (if (glibc32) readdir64(dir) else readdir(dir)) orelse return null;
        // 64 位 inode、偏移和 16 位记录长度之后，Darwin 还有 16 位的名字长度。
        // d_type 后紧跟零结尾的 d_name；不把目录记录当成固定大小的数组。
        const kind: usize = if (darwin) 20 else 18;
        is_dir.* = if (entry[kind] == 4) 1 else 0; // DT_DIR，不跟随符号链接
        return (entry + kind + 1) as [*:0]const u8;
    }
    return null;
}

export fn bs_dir_close(dir: *anyopaque) void {
    if (darwin or linux) _ = closedir(dir);
}

export fn bs_touch_path(path: [*:0]const u8) i32 {
    if (darwin or linux) {
        const at_fdcwd: i32 = if (darwin) -2 else -100;
        if (#size_of(usize) == 8) return utimensat(at_fdcwd, path, null, 0);
        if (glibc32) return __utimensat64(at_fdcwd, path, null, 0);
        return __utimensat_time64(at_fdcwd, path, null, 0);
    }
    return -1;
}

extern fn opendir(path: [*:0]const u8) ?*anyopaque;
extern fn readdir(dir: *anyopaque) ?[*]const u8;
extern fn readdir64(dir: *anyopaque) ?[*]const u8;
extern fn closedir(dir: *anyopaque) i32;
extern fn utimensat(fd: i32, path: [*:0]const u8, times: ?*const [2]c.Timespec, flags: i32) i32;
extern fn __utimensat64(fd: i32, path: [*:0]const u8, times: ?*const [2]c.Timespec, flags: i32) i32;
extern fn __utimensat_time64(fd: i32, path: [*:0]const u8, times: ?*const [2]c.Timespec, flags: i32) i32;

pub fn open(path: [*:0]const u8, flags: i32, mode: u32) i32 {
    if (darwin or linux) {
        if (glibc32) return open64(path, flags, mode);
        return native_open(path, flags, mode);
    }
    return -1;
}

pub fn lseek(fd: i32, off: i64, whence: i32) i64 {
    if (darwin or linux) {
        if (glibc32) return lseek64(fd, off, whence);
        return native_lseek(fd, off, whence);
    }
    return -1;
}

// 和已有的运行时 ABI 共用实现，保留 errno 供调用者决定如何处理 EINTR。
pub const pread = bs_pread;
pub const pwrite = bs_pwrite;

export fn bs_pread(fd: i32, buf: [*]u8, n: usize, off: i64) isize {
    if (darwin or linux) {
        if (glibc32) return pread64(fd, buf, n, off);
        return native_pread(fd, buf, n, off);
    }
    return -1;
}

export fn bs_pwrite(fd: i32, data: [*]const u8, n: usize, off: i64) isize {
    if (darwin or linux) {
        if (glibc32) return pwrite64(fd, data, n, off);
        return native_pwrite(fd, data, n, off);
    }
    return -1;
}

// MAP_FAILED 是全 1，不能拿 null 表示失败。
pub fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize {
    return #int_from_ptr(bs_mmap(addr, len, prot, flags, fd, off) orelse return 0);
}

export fn bs_mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) ?*anyopaque {
    if (darwin or linux) {
        if (glibc32) return mmap64(addr, len, prot, flags, fd, off);
        return native_mmap(addr, len, prot, flags, fd, off);
    }
    return #ptr_from_int(*anyopaque, ~(0 as usize));
}

pub fn munmap(addr: usize, len: usize) i32 {
    if (darwin or linux) return native_munmap(addr, len);
    return -1;
}

@link_name("munmap") extern fn native_munmap(addr: usize, len: usize) i32;
@link_name("open") extern fn native_open(path: [*:0]const u8, flags: i32, ...) i32;
@link_name("lseek") extern fn native_lseek(fd: i32, off: i64, whence: i32) i64;
@link_name("pread") extern fn native_pread(fd: i32, buf: [*]u8, n: usize, off: i64) isize;
@link_name("pwrite") extern fn native_pwrite(fd: i32, data: [*]const u8, n: usize, off: i64) isize;
@link_name("mmap") extern fn native_mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) ?*anyopaque;
extern fn open64(path: [*:0]const u8, flags: i32, ...) i32;
extern fn lseek64(fd: i32, off: i64, whence: i32) i64;
extern fn pread64(fd: i32, buf: [*]u8, n: usize, off: i64) isize;
extern fn pwrite64(fd: i32, data: [*]const u8, n: usize, off: i64) isize;
extern fn mmap64(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) ?*anyopaque;

// 带 CLOEXEC 的管道（子进程不继承）：Linux 的 pipe2；macOS 没有，pipe 以后两头各 fcntl(F_SETFD, FD_CLOEXEC)
pub fn pipe_cloexec(fds: *[2]i32) i32 {
    if (darwin) {
        if (pipe(fds) != 0) return -1;
        set_cloexec(fds[0]);
        set_cloexec(fds[1]);
        return 0;
    } else if (linux) {
        return pipe2(fds, o_cloexec);
    } else {
        return -1;
    }
}

// fd 设 FD_CLOEXEC（macOS 上建套接字、管道、accept 时要补：没有 SOCK_CLOEXEC / pipe2 / accept4）
pub fn set_cloexec(fd: i32) void {
    if (darwin or linux) _ = fcntl(fd, 2, 1); // F_SETFD、FD_CLOEXEC（两边一样）
}

extern fn pipe2(fds: *[2]i32, flags: i32) i32;
extern fn pipe(fds: *[2]i32) i32;
extern fn fcntl(fd: i32, cmd: i32, ...) i32;

// ---------------------------------------------------------------- 套接字

// 套接字的类型（MIPS 上两个反过来）、SOL_SOCKET 和 SO_REUSEADDR（macOS、MIPS 的是 BSD 的数；Windows 的 SOCK_* 同 Linux 的）
pub const sock_stream: i32 = if (mips) 2 else 1;
pub const sock_dgram: i32 = if (mips) 1 else 2;
pub const sol_socket: i32 = if (darwin or mips) 0xFFFF else 1;
pub const so_reuseaddr: i32 = if (darwin or mips) 4 else 2;

// socket 的类型上带 CLOEXEC：Linux 的 SOCK_CLOEXEC；macOS 没有（类型照原样、建完 after_socket 补）
pub const sock_cloexec: i32 = if (darwin) 0 else 0x80000;
// 写给已经关了的对方不发 SIGPIPE：Linux 在 send 上带 MSG_NOSIGNAL；macOS 没有这个标志，建套接字时设 SO_NOSIGPIPE（after_socket）
pub const msg_nosignal: i32 = if (darwin) 0 else 0x4000;

// 新建的、accept 来的套接字：macOS 上补 FD_CLOEXEC 和 SO_NOSIGPIPE（Linux 在 socket / accept4 的标志里给了，什么都不做）
pub fn after_socket(fd: i32) void {
    if (darwin) {
        set_cloexec(fd);
        var one: i32 = 1;
        _ = setsockopt(fd, 0xFFFF, 0x1022, &one, 4); // SOL_SOCKET、SO_NOSIGPIPE
    }
}

// accept 一个连接，带 CLOEXEC：Linux 的 accept4；macOS 没有，accept 以后补
pub fn accept_cloexec(fd: i32) i32 {
    if (darwin) {
        const s = accept(fd, null, null);
        if (s >= 0) after_socket(s);
        return s;
    } else if (linux) {
        return accept4(fd, null, null, 0x80000); // SOCK_CLOEXEC
    } else {
        return -1;
    }
}

extern fn setsockopt(fd: i32, level: i32, name: i32, value: *const i32, len: u32) i32;
extern fn accept(fd: i32, addr: ?*[28]u8, len: ?*u32) i32;
extern fn accept4(fd: i32, addr: ?*[28]u8, len: ?*u32, flags: i32) i32;

// ---------------------------------------------------------------- 时钟、sysconf

pub const sc_nprocessors_onln: i32 = if (darwin) 58 else 84;

// 普通睡眠的 tv_nsec 是 C long，内核 futex_time64 的两个字段都是 i64。两种布局分开写。
pub const sleep_ns = bs_sleep_ns;

export fn bs_sleep_ns(ns: u64) void {
    if (darwin or linux) {
        var request = c.Timespec{ .sec = (ns / 1000000000) as i64, .nsec = (ns % 1000000000) as isize };
        while (true) {
            var remaining: c.Timespec = .{};
            const rc = if (#size_of(usize) == 8) nanosleep(&request, &remaining) else if (glibc32) __nanosleep64(&request, &remaining) else __nanosleep_time64(&request, &remaining);
            if (rc == 0 or errno() != eintr) return;
            request = remaining;
        }
    } else {
        _ = ns;
    }
}

extern fn nanosleep(req: *const c.Timespec, rem: *c.Timespec) i32;
extern fn __nanosleep64(req: *const c.Timespec, rem: *c.Timespec) i32;
extern fn __nanosleep_time64(req: *const c.Timespec, rem: *c.Timespec) i32;

// ---------------------------------------------------------------- 等一个地址

// Linux 的 futex_time64 和 io_uring_enter 都接收 __kernel_timespec。
pub const KernelTimespec = struct {
    sec: i64,
    nsec: i64,

    pub fn from_ns(ns: u64) KernelTimespec {
        return .{ .sec = (ns / 1000000000) as i64, .nsec = (ns % 1000000000) as i64 };
    }
};

// 等 *addr 不是 expect 了（或者被叫醒、超时；可能假醒，调用方要再查）；timeout_ns 是 null 时一直等。超时返回 false。
// Linux 的 futex（FUTEX_WAIT_PRIVATE；系统调用号 x86_64 是 202、aarch64 这些用内核通用表的是 98）；
// macOS 的 __ulock_wait（UL_COMPARE_AND_WAIT，libc++ 的 atomic::wait 也用它；超时按微秒，0 是一直等）
pub fn wait_address(addr: *const u32, expect: u32, timeout_ns: ?u64) bool {
    if (darwin) {
        var us: u32 = 0;
        if (timeout_ns) |t| us = #max(1, #min(t / 1000, 0xFFFFFFFF)) as u32;
        const r = __ulock_wait(1, addr, expect as u64, us);
        return !(r < 0 and errno() == etimedout);
    } else if (linux) {
        if (timeout_ns) |t| {
            var ts = KernelTimespec.from_ns(t);
            return syscall(sys_futex, addr, 128, expect, &ts, 0, 0) == 0; // 超时是 -1（ETIMEDOUT）
        }
        _ = syscall(sys_futex, addr, 128, expect, 0, 0, 0);
        return true;
    } else {
        return true;
    }
}

// 叫醒等 addr 的：一个或者全部（macOS 的 ULF_WAKE_ALL 是 0x100）
pub fn wake_address(addr: *const u32, all: bool) void {
    if (darwin) {
        _ = __ulock_wake(if (all) 0x101 else 1, addr, 0);
    } else if (linux) {
        const n: i32 = if (all) 0x7FFFFFFF else 1;
        _ = syscall(sys_futex, addr, 129, n, 0, 0, 0); // FUTEX_WAKE_PRIVATE
    }
}

// i686、armv7：futex_time64（422，5.1 起；超时是 64 位的 timespec，同上面的 KernelTimespec），原来的 futex（240）收 32 位的
const sys_futex: isize = if (builtin.arch == "x86_64") 202 else if (builtin.arch == "powerpc64le") 221 else if (builtin.arch == "s390x") 238 else if (builtin.arch == "mips64el") 5194 else if (builtin.arch == "i686" or builtin.arch == "armv7") 422 else 98; // PowerPC、s390x、MIPS（N64 从 5000 起）、i386、32 位 ARM 有自己的系统调用表

// 当前线程的系统编号（调试、日志用）：Linux / 安卓的 gettid（系统调用号 x86_64 是 186、内核通用表的是 178），
// macOS 的 pthread_threadid_np（没有 gettid；syscall(186) 在那里是 -1）
pub fn thread_id() u64 {
    if (darwin) {
        var t: u64 = 0;
        _ = pthread_threadid_np(null, &t);
        return t;
    } else if (linux) {
        return syscall(sys_gettid) as u64;
    } else {
        return 0;
    }
}

const sys_gettid: isize = if (builtin.arch == "x86_64") 186 else if (builtin.arch == "powerpc64le") 207 else if (builtin.arch == "s390x") 236 else if (builtin.arch == "mips64el") 5178 else if (builtin.arch == "i686" or builtin.arch == "armv7") 224 else 178;
extern fn pthread_threadid_np(thread: ?*anyopaque, id: *u64) i32;

// ---------------------------------------------------------------- 随机数

// 系统的密码学安全的随机数写进 p，最多 n 个字节：返回写了几个；被信号打断的是 0（再调一次），拿不到是 -1。
// Linux 和安卓（API 28 起）的 getrandom；macOS 的 getentropy（一次最多 256 字节，没有 getrandom）
pub fn random(p: [*]u8, n: usize) isize {
    if (darwin) {
        const k = #min(n, 256);
        return if (getentropy(p, k) == 0) k as isize else -1;
    } else if (linux) {
        const got = getrandom(p, n, 0);
        return if (got < 0 and errno() == eintr) 0 else got;
    } else {
        return -1;
    }
}

extern fn getentropy(buf: [*]u8, len: usize) i32;
extern fn getrandom(buf: [*]u8, len: usize, flags: u32) isize;

extern fn syscall(n: isize, ...) isize; // long syscall(long, ...)：32 位的系统上 4 字节
extern fn __ulock_wait(op: u32, addr: *const u32, value: u64, timeout_us: u32) i32;
extern fn __ulock_wake(op: u32, addr: *const u32, wake_value: u64) i32;
