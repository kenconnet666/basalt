//*
POSIX 系统（Linux、macOS）上两边不一样的那几样收在一处（2026-12-13 移植 macOS 时自己定的：std 别的模块只调这里，不各写一份 Linux 的）：
取 errno 和要比的几个 errno 的值、open / socket 的标志、AT_FDCWD、时钟和 sysconf 的编号、等一个地址（Linux 的 futex、macOS 的 __ulock）、
带 CLOEXEC 的管道 / 套接字、按偏移读写。数值照两边的系统头文件（Linux 的 asm-generic 和 x86、macOS 的 <sys/errno.h> / <sys/fcntl.h>……）。
条件都是编译期就知道的 if：另一个系统的那支不查、不生成，它的外部函数也不会被引用。Windows 不用这里——但这些函数被别的模块调到时是外部可见的、
链接时去不掉，所以每个都写成三支（macOS、Linux 和安卓、别的），别的系统（Windows）上那支什么外部函数都不引用。
*//

import builtin;
import .startup;
import .pages;
import .descriptors;
import std.core.c;

pub const darwin = descriptors.darwin;
pub const bionic = descriptors.bionic;
const linux = descriptors.linux;
pub const wasi = descriptors.wasi;
// 经 C 库的 POSIX 接口调的系统：文件、目录、时钟这些（WASI 没有进程、信号、管道、mmap、futex）
const libc_posix = darwin or linux or wasi;
pub const errno = descriptors.errno;

// MIPS 的 Linux：很多常量照 IRIX 的数（errno 的后一半、open 的标志、mmap 的标志、套接字的类型和选项、几个信号），和别的架构的不一样
pub const mips = builtin.arch == "mips64el";

// mmap 的标志：私有、匿名、不预留交换（Linux 的 MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE 是 0x4022；macOS 的匿名是 0x1000，
// 没有 MAP_NORESERVE——以前写死 Linux 的数，macOS 上 mmap 失败、Gpa 什么都要不到；MIPS 的匿名是 0x800、不预留是 0x400）
pub const map_private_anon = pages.no_reserve;
// MAP_SHARED | MAP_POPULATE（io_uring 的环，只有 Linux）
pub const map_shared_populate: i32 = if (mips) 0x10001 else 0x8001;

// WASI 的 errno 是自己的一套（wasi-libc 的 __errno_values.h，按名字的字母序编号）
pub const eperm: i32 = if (wasi) 63 else 1;
pub const enoent: i32 = if (wasi) 44 else 2;
pub const eintr = descriptors.eintr;
pub const enomem: i32 = if (wasi) 48 else 12;
pub const eacces: i32 = if (wasi) 2 else 13;
pub const enotcapable: i32 = if (wasi) 76 else -1; // 出了沙箱（--dir 没给的文件夹）；别的系统没有
pub const eexist: i32 = if (wasi) 20 else 17;
pub const enotdir: i32 = if (wasi) 54 else 20;
pub const eisdir: i32 = if (wasi) 31 else 21;
pub const einval: i32 = if (wasi) 28 else 22;
pub const enfile: i32 = if (wasi) 41 else 23;
pub const emfile: i32 = if (wasi) 33 else 24;
pub const enospc: i32 = if (wasi) 51 else 28;
pub const epipe: i32 = if (wasi) 64 else 32;
pub const eagain: i32 = if (darwin) 35 else if (wasi) 6 else 11;
pub const enametoolong: i32 = if (darwin) 63 else if (mips) 78 else if (wasi) 37 else 36;
pub const enotempty: i32 = if (darwin) 66 else if (mips) 93 else if (wasi) 55 else 39;
pub const eaddrinuse: i32 = if (darwin) 48 else if (mips) 125 else if (wasi) 3 else 98;
pub const eaddrnotavail: i32 = if (darwin) 49 else if (mips) 126 else if (wasi) 4 else 99;
pub const enetunreach: i32 = if (darwin) 51 else if (mips) 128 else if (wasi) 40 else 101;
pub const econnaborted: i32 = if (darwin) 53 else if (mips) 130 else if (wasi) 13 else 103;
pub const econnreset: i32 = if (darwin) 54 else if (mips) 131 else if (wasi) 15 else 104;
pub const enobufs: i32 = if (darwin) 55 else if (mips) 132 else if (wasi) 42 else 105;
pub const etimedout: i32 = if (darwin) 60 else if (mips) 145 else if (wasi) 73 else 110;
pub const econnrefused: i32 = if (darwin) 61 else if (mips) 146 else if (wasi) 14 else 111;
pub const ehostunreach: i32 = if (darwin) 65 else if (mips) 148 else if (wasi) 23 else 113;
pub const einprogress: i32 = if (darwin) 36 else if (mips) 150 else if (wasi) 26 else 115;

// ---------------------------------------------------------------- 文件

// 读写的方式：Linux、macOS 是 0 / 1 / 2；WASI 的只读、只写是两个位（都不带是 EINVAL）
pub const o_rdonly: i32 = if (wasi) 0x4000000 else 0;
pub const o_wronly: i32 = if (wasi) 0x10000000 else 1;
pub const o_rdwr: i32 = if (wasi) o_rdonly | o_wronly else 2;
pub const o_creat: i32 = if (darwin) 0x200 else if (mips) 0x100 else if (wasi) 0x1000 else 0x40;
pub const o_excl: i32 = if (darwin) 0x800 else if (mips) 0x400 else if (wasi) 0x4000 else 0x80;
pub const o_trunc: i32 = if (darwin) 0x400 else if (wasi) 0x8000 else 0x200;
pub const o_append: i32 = if (darwin or mips) 0x8 else if (wasi) 0x1 else 0x400;
pub const o_cloexec = descriptors.o_cloexec;

// 标准库的文件偏移一律 64 位。32 位 glibc 要用同一组大文件接口（尤其是打开时要有 O_LARGEFILE）。
// 64 位和 musl 的默认 off_t 已是 64 位，musl 不保证还导出带 64 后缀的符号。
const glibc32 = pages.glibc32;

const at_fdcwd: i32 = if (darwin or wasi) -2 else -100;
const darwin_inode64 = darwin and builtin.arch == "x86_64";
// MIPS n64 的 glibc 虽然 off_t 已经是 64 位，但 fstatat / fstatat64 的 st_size 分别在 72 / 80。不链 C 库时 std.crt 也按 fstatat64 的
// 布局填（std/crt/linux/abi.mips64el.bsl）
const mips_stat64 = if (mips and linux) builtin.libc == "glibc" or builtin.libc == "none" else false;

// 对外沿用 basalt_rt.h 的 BsStat。fstatat 由系统库按内核版本选择入口，兼容没有 statx 的内核。
pub const Stat = struct { size: u64, mtime_ns: i64, mode: u32, reserved: u32 = 0 };
pub const stat_path = bs_stat_path;

// 系统 stat 只给用到的字段命名。参数依次是 mode、size、mtime 的偏移和总字节数。
// Linux 的 time64 结构在 i686 按 4 对齐，在 ARMv7 按 8 对齐，musl 在旧时间字段之后追加新字段。
const LinuxStat(
    comptime mode_at: usize, comptime size_at: usize, comptime time_at: usize, comptime bytes: usize
) = struct {
    prefix: [mode_at]u8,
    mode: u32,
    ids: [size_at - mode_at - 4]u8,
    size: u64,
    blocks: [time_at - size_at - 8]u8,
    mtime: c.Timespec,
    rest: [bytes - time_at - 16]u8,
};

const DarwinStat = struct {
    dev: u32,
    mode: u16,
    ids: [42]u8,
    mtime: c.Timespec,
    other_times: [32]u8,
    size: u64,
    rest: [40]u8,
};

fn StatType() type {
    if (darwin) return DarwinStat;
    if (wasi) return LinuxStat(24, 48, 88, 144); // wasi-libc 的 struct stat：dev、ino、nlink 各 8 字节，mode 在 24，size 在 48，mtim 在 88
    if (!linux) return anyopaque;
    if (builtin.arch == "i686") return if (glibc32) LinuxStat(16, 40, 76, 108) else LinuxStat(16, 44, 112, 144);
    if (builtin.arch == "armv7") return if (glibc32) LinuxStat(16, 40, 80, 112) else LinuxStat(16, 48, 120, 152);
    if (mips) return if (mips_stat64) LinuxStat(32, 80, 104, 216) else LinuxStat(32, 64, 96, 208);
    if (builtin.arch == "s390x") return LinuxStat(24, 48, 72, 144);
    if (builtin.arch == "x86_64" or builtin.arch == "powerpc64le") return LinuxStat(24, 48, 88, 144);
    if (builtin.arch == "aarch64" or builtin.arch == "riscv64" or builtin.arch == "loongarch64")
        return LinuxStat(16, 48, 88, 128);
    #compile_error("missing POSIX stat layout");
}

const NativeStat = StatType();

export fn bs_stat_path(path: [*:0]const u8, out: *Stat) i32 {
    return stat_at(at_fdcwd, path, 0, out);
}

fn stat_at(dir: i32, path: [*:0]const u8, flags: i32, out: *Stat) i32 {
    if (libc_posix) {
        var st: NativeStat = undefined;
        const rc = if (wasi) fstatat(dir, path, &st, flags)
            else if (darwin_inode64) fstatat_inode64(dir, path, &st, flags)
            else if (mips_stat64) fstatat64(dir, path, &st, flags)
            else if (glibc32) __fstatat64_time64(dir, path, &st, flags)
            else if (#size_of(usize) == 4) __fstatat_time64(dir, path, &st, flags)
            else fstatat(dir, path, &st, flags);
        if (rc != 0) return -1;
        out.* = .{ .size = st.size, .mtime_ns = timestamp_ns(st.mtime), .mode = st.mode };
        return 0;
    }
    return -1;
}

// 秒数范围比 i64 纳秒大，先完整计算再限制到边界，避免最早那一秒乘法溢出。
fn timestamp_ns(t: c.Timespec) i64 {
    const ns = (t.sec as i128) * 1000000000 + (t.nsec as i128);
    const limit: i128 = 1 << 63;
    return #max(-limit, #min(ns, limit - 1)) as i64;
}

test "文件修改时间在纳秒边界饱和，最早一秒里的有效部分保留精度" {
    const hi: i64 = 9223372036854775807;
    const lo: i64 = -9223372036854775808;
    try #expect(timestamp_ns(.{ .sec = 9223372036, .nsec = 854775806 }) == hi - 1);
    try #expect(timestamp_ns(.{ .sec = 9223372036, .nsec = 854775808 }) == hi);
    try #expect(timestamp_ns(.{ .sec = -9223372037, .nsec = 145224193 }) == lo + 1);
    try #expect(timestamp_ns(.{ .sec = -9223372037, .nsec = 145224191 }) == lo);
}

extern fn fstatat(fd: i32, path: [*:0]const u8, st: *NativeStat, flags: i32) i32;
@link_name("fstatat$INODE64") extern fn fstatat_inode64(fd: i32, path: [*:0]const u8, st: *NativeStat, flags: i32) i32;
extern fn fstatat64(fd: i32, path: [*:0]const u8, st: *NativeStat, flags: i32) i32;
extern fn __fstatat64_time64(fd: i32, path: [*:0]const u8, st: *NativeStat, flags: i32) i32;
extern fn __fstatat_time64(fd: i32, path: [*:0]const u8, st: *NativeStat, flags: i32) i32;

// 目录流由 C 库缓冲，名字借用到下次读取或关闭。
pub const dir_open = bs_dir_open;
pub const dir_next = bs_dir_next;
pub const dir_close = bs_dir_close;
pub const touch_path = bs_touch_path;
pub const real_path = bs_real_path;

export fn bs_dir_open(path: [*:0]const u8) ?*anyopaque {
    if (darwin_inode64) return opendir_inode64(path);
    if (libc_posix) return opendir(path);
    return null;
}

export fn bs_dir_next(dir: *anyopaque, is_dir: *i32) ?[*:0]const u8 {
    if (libc_posix) {
        // readdir 在正常结束时不改 errno。上次调用之后的分配、文件操作可能留有错误。
        descriptors.errno_ptr().* = 0;
        const entry = (if (darwin_inode64) readdir_inode64(dir)
            else if (glibc32) readdir64(dir)
            else readdir(dir)) ?? return null;
        // 64 位 inode、偏移和 16 位记录长度之后，Darwin 还有 16 位的名字长度。
        // d_type 后紧跟零结尾的 d_name；不把目录记录当成固定大小的数组。
        // WASI 的目录项只有 64 位的 inode、d_type 和名字（DT_DIR 是 3）
        const kind: usize = if (darwin) 20 else if (wasi) 8 else 18;
        is_dir.* = if (entry[kind] == (if (wasi) 3 else 4)) 1 else 0; // DT_DIR，不跟随符号链接
        return (entry + kind + 1) as [*:0]const u8;
    }
    return null;
}

export fn bs_dir_close(dir: *anyopaque) void {
    if (libc_posix) _ = closedir(dir);
}

// at：改成哪一刻（访问时间也是它）；null 是现在
export fn bs_touch_path(path: [*:0]const u8, at: ?*const i64) i32 {
    if (libc_posix) {
        var both: [2]KernelTimespec = undefined;
        if (at) |ns| {
            const early = ns.* % 1000000000 < 0; // 1970 年以前：秒往早处取，纳秒总是正的
            if (wasi and ns.* < 0) { descriptors.errno_ptr().* = 28; return -1; } // WASI 的时间没有负的（EINVAL）
            both = #splat([2]KernelTimespec, .{
                .sec = ns.* / 1000000000 - (if (early) 1 as i64 else 0),
                .nsec = ns.* % 1000000000 + (if (early) 1000000000 as i64 else 0)
            });
        }
        const times = if (at != null) &both else null;
        if (#size_of(usize) == 8 or wasi) return utimensat(at_fdcwd, path, times, 0); // WASI 的 time_t 本来就是 64 位
        if (glibc32) return __utimensat64(at_fdcwd, path, times, 0);
        return __utimensat_time64(at_fdcwd, path, times, 0);
    }
    return -1;
}

// 路径实际指到哪（符号链接走到头、去掉 . 和 ..）：写进 out、给出长度；失败是 -1（看 errno）。
// out 要放得下 PATH_MAX（Linux 4096、macOS 1024）。WASI 没有
export fn bs_real_path(path: [*:0]const u8, out: *[4096]u8) isize {
    if (darwin or linux) {
        const p = realpath(path, out) ?? return -1;
        var n: usize = 0;
        while (p[n] != 0) n += 1;
        return n as isize;
    }
    return -1;
}

extern fn realpath(path: [*:0]const u8, out: [*]u8) ?[*]const u8;
@link_name("opendir$INODE64") extern fn opendir_inode64(path: [*:0]const u8) ?*anyopaque;
@link_name("readdir$INODE64") extern fn readdir_inode64(dir: *anyopaque) ?[*]const u8;
extern fn opendir(path: [*:0]const u8) ?*anyopaque;
extern fn readdir(dir: *anyopaque) ?[*]const u8;
extern fn readdir64(dir: *anyopaque) ?[*]const u8;
extern fn closedir(dir: *anyopaque) i32;
extern fn utimensat(fd: i32, path: [*:0]const u8, times: ?*const [2]KernelTimespec, flags: i32) i32;
extern fn __utimensat64(fd: i32, path: [*:0]const u8, times: ?*const [2]KernelTimespec, flags: i32) i32;
extern fn __utimensat_time64(fd: i32, path: [*:0]const u8, times: ?*const [2]KernelTimespec, flags: i32) i32;

pub const read_retry = descriptors.read_retry;
pub const open = descriptors.open;
pub const environment = startup.environment;

pub fn lseek(fd: i32, off: i64, whence: i32) i64 {
    if (libc_posix) {
        if (glibc32) return lseek64(fd, off, whence);
        return native_lseek(fd, off, whence);
    }
    return -1;
}

/// 打开的文件多长，-1 是错（看 errno）。Linux 按 fd 问（AT_EMPTY_PATH）；macOS、WASI 没有这个，挪到末尾看一眼再挪回来
pub fn file_len(fd: i32) i64 {
    if (linux) {
        var st: Stat = undefined;
        return if (stat_at(fd, "", 0x1000, &st) != 0) -1 else st.size as i64;
    }
    const at = lseek(fd, 0, 1); // SEEK_CUR
    if (at < 0) return -1;
    const end = lseek(fd, 0, 2); // SEEK_END
    return if (lseek(fd, at, 0) < 0) -1 else end;
}

/// 改成 n 字节长：短了截掉，长了后面是 0
pub fn set_file_len(fd: i32, n: i64) i32 {
    if (libc_posix) return if (glibc32) ftruncate64(fd, n) else native_ftruncate(fd, n);
    return -1;
}

/// 写过的都落到盘上（断电也在）。macOS 的 fsync 只交给盘的缓存，要 F_FULLFSYNC；文件系统不认它时退回 fsync
pub fn sync_file(fd: i32) i32 {
    if (darwin) if (fcntl(fd, 51) == 0) return 0;
    if (libc_posix) return fsync(fd);
    return -1;
}

// 和已有的运行时 ABI 共用实现，保留 errno 供调用者决定如何处理 EINTR。
pub const pread = bs_pread;
pub const pwrite = bs_pwrite;

export fn bs_pread(fd: i32, buf: [*]u8, n: usize, off: i64) isize {
    if (libc_posix) {
        if (glibc32) return pread64(fd, buf, n, off);
        return native_pread(fd, buf, n, off);
    }
    return -1;
}

export fn bs_pwrite(fd: i32, data: [*]const u8, n: usize, off: i64) isize {
    if (libc_posix) {
        if (glibc32) return pwrite64(fd, data, n, off);
        return native_pwrite(fd, data, n, off);
    }
    return -1;
}
pub const mmap = pages.mmap;
pub const munmap = pages.munmap;

@link_name("lseek") extern fn native_lseek(fd: i32, off: i64, whence: i32) i64;
@link_name("pread") extern fn native_pread(fd: i32, buf: [*]u8, n: usize, off: i64) isize;
@link_name("pwrite") extern fn native_pwrite(fd: i32, data: [*]const u8, n: usize, off: i64) isize;
@link_name("ftruncate") extern fn native_ftruncate(fd: i32, n: i64) i32;
extern fn ftruncate64(fd: i32, n: i64) i32;
extern fn fsync(fd: i32) i32;
extern fn lseek64(fd: i32, off: i64, whence: i32) i64;
extern fn pread64(fd: i32, buf: [*]u8, n: usize, off: i64) isize;
extern fn pwrite64(fd: i32, data: [*]const u8, n: usize, off: i64) isize;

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

// 终端的主端：另一头（子进程那边）都关了以后，Linux 读它给 EIO，不是 0。e 是 read 的 errno；这种的算读到结尾
pub fn hung_up(fd: i32, e: i32) bool {
    return e == 5 and isatty(fd) == 1; // EIO
}

extern fn isatty(fd: i32) i32;

// fd 设 FD_CLOEXEC（macOS 上建套接字、管道、accept 时要补：没有 SOCK_CLOEXEC / pipe2 / accept4）
pub fn set_cloexec(fd: i32) void {
    if (darwin or linux) _ = fcntl(fd, 2, 1); // F_SETFD、FD_CLOEXEC（两边一样）
}

extern fn pipe2(fds: *[2]i32, flags: i32) i32;
extern fn pipe(fds: *[2]i32) i32;
extern fn fcntl(fd: i32, cmd: i32, ...) i32;

/// 抄一个句柄，号在 3 以后，带 CLOEXEC；不行是负的
pub fn dup_cloexec(fd: i32) i32 {
    return if (darwin or linux) fcntl(fd, if (darwin) 67 else 1030, 3) else -1; // F_DUPFD_CLOEXEC
}

/// 不等 / 等：O_NONBLOCK。事件循环没有 io_uring 时用（监听的、连着的）；读不出现在的标志时什么也不做
pub fn set_nonblock(fd: i32, on: bool) void {
    if (darwin or linux) {
        const bit: i32 = if (darwin) 0x4 else if (mips) 0x80 else 0x800;
        const now = fcntl(fd, 3); // F_GETFL
        if (now < 0 or (now & bit != 0) == on) return;
        _ = fcntl(fd, 4, if (on) now | bit else now & ~bit); // F_SETFL
    }
}

/// 设成了不等的没有（同上，只有 macOS、Linux 看得出来）
pub fn is_nonblock(fd: i32) bool {
    if (darwin or linux) {
        const now = fcntl(fd, 3);
        return now >= 0 and now & (if (darwin) 0x4 else if (mips) 0x80 else 0x800) != 0;
    }
    return false;
}

/// 能挪位置的：普通文件。管道、套接字、终端、inotify 不能
pub fn seekable(fd: i32) bool {
    return lseek(fd, 0, 1) >= 0;
}

// ---------------------------------------------------------------- 套接字

/// 收发不等（没有就 EAGAIN）。macOS 上只有收认它：发的照等（XNU 的 sosendcheck 只看套接字自己是不是不等的），
/// 要不等地发得先 set_nonblock；套接字上攒着的错（connect 完了是 0 还是哪个 errno）
pub const msg_dontwait: i32 = if (darwin) 0x80 else 0x40;

pub fn socket_error(fd: i32) i32 {
    if (darwin or linux) {
        var e: i32 = 0;
        var len: u32 = 4;
        return if (getsockopt(fd, sol_socket, if (darwin or mips) 0x1007 else 4, &e, &len) == 0) e else errno(); // SO_ERROR
    }
    return 0;
}

extern fn getsockopt(fd: i32, level: i32, name: i32, value: *i32, len: *u32) i32;

// 套接字的类型（MIPS 上两个反过来）、SOL_SOCKET 和 SO_REUSEADDR（macOS、MIPS 的是 BSD 的数；Windows 的 SOCK_* 同 Linux 的）
pub const sock_stream: i32 = if (mips) 2 else 1;
pub const sock_dgram: i32 = if (mips) 1 else 2;
pub const sol_socket: i32 = if (darwin or mips) 0xFFFF else 1;
pub const so_reuseaddr: i32 = if (darwin or mips) 4 else 2;
pub const so_reuseport: i32 = if (darwin or mips) 0x200 else 15;
pub const so_broadcast: i32 = if (darwin or mips) 0x20 else 6;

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

extern fn bs_flush_stdout() void;

export fn bs_sleep_ns(ns: u64) void {
    if (libc_posix) {
        if (ns >= 1_000_000) bs_flush_stdout(); // 要歇下来了：接到管道上的，攒着的先让人看见
        var request = c.Timespec{ .sec = (ns / 1000000000) as i64, .nsec = (ns % 1000000000) as isize };
        while (true) {
            var remaining: c.Timespec = .{};
            const rc = if (#size_of(usize) == 8 or wasi) nanosleep(&request, &remaining)
                else if (glibc32) __nanosleep64(&request, &remaining)
                else __nanosleep_time64(&request, &remaining);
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
        if (timeout_ns != null) us = #max(1, #min(timeout_ns / 1000, 0xFFFFFFFF)) as u32;
        const r = __ulock_wait(1, addr, expect as u64, us);
        return !(r < 0 and errno() == etimedout);
    } else if (linux) {
        if (timeout_ns != null) {
            var ts = KernelTimespec.from_ns(timeout_ns);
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
const sys_futex: isize = if (builtin.arch == "x86_64") 202
    else if (builtin.arch == "powerpc64le") 221
    else if (builtin.arch == "s390x") 238
    else if (builtin.arch == "mips64el") 5194
    else if (builtin.arch == "i686" or builtin.arch == "armv7") 422
    else 98; // PowerPC、s390x、MIPS（N64 从 5000 起）、i386、32 位 ARM 有自己的系统调用表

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

const sys_gettid: isize = if (builtin.arch == "x86_64") 186
    else if (builtin.arch == "powerpc64le") 207
    else if (builtin.arch == "s390x") 236
    else if (builtin.arch == "mips64el") 5178
    else if (builtin.arch == "i686" or builtin.arch == "armv7") 224
    else 178;
extern fn pthread_threadid_np(thread: ?*anyopaque, id: *u64) i32;

// ---------------------------------------------------------------- 随机数

// random_read 保留 errno。被信号打断时返回 0，交给标准库重试。
pub fn random(p: [*]u8, n: usize) isize {
    const got = startup.random_read(p, n);
    if (linux and got < 0 and errno() == eintr) return 0;
    return got;
}

extern fn syscall(n: isize, ...) isize; // long syscall(long, ...)：32 位的系统上 4 字节
extern fn __ulock_wait(op: u32, addr: *const u32, value: u64, timeout_us: u32) i32;
extern fn __ulock_wake(op: u32, addr: *const u32, wake_value: u64) i32;
