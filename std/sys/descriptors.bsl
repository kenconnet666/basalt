// 宿主诊断和普通文件共用的 POSIX 入口。启动和 panic 期间只依赖平台布局与 libc。
import builtin;
import .pages;

pub const darwin = builtin.os == .macos;
// 安卓：Linux 内核（系统调用、布局同 Linux）+ Bionic 的 C 库（errno 是 __errno()）
pub const bionic = builtin.os == .android;
// Linux 的内核（含安卓）：系统调用、布局照 Linux
pub const linux = builtin.os == .linux or bionic;
// WASI（wasm32-wasi）：wasi-libc 照 POSIX 的 C 接口（open、fstatat、opendir、nanosleep……），常量是它自己的一套（errno、open 的标志、
// AT_FDCWD、目录项的布局）
pub const wasi = builtin.os == .wasi;

// ---------------------------------------------------------------- errno

pub fn errno_ptr() *i32 {
    if (darwin) return __error();
    if (bionic) return __errno();
    return __errno_location();
}

pub fn errno() i32 {
    if (darwin or linux or wasi) return errno_ptr().*;
    return 0;
}

extern fn __errno_location() *i32;
extern fn __error() *i32;
extern fn __errno() *i32;

pub const eintr: i32 = if (wasi) 27 else 4;
pub const epipe: i32 = if (wasi) 64 else 32;
pub const o_cloexec: i32 = if (darwin) 0x1000000 else if (wasi) 0 else 0x80000; // WASI 没有 exec，O_CLOEXEC 是 0

pub fn open(path: [*:0]const u8, flags: i32, mode: u32) i32 {
    if (darwin or linux or wasi) {
        if (pages.glibc32) return open64(path, flags, mode);
        return native_open(path, flags, mode);
    }
    return -1;
}

@link_name("open") extern fn native_open(path: [*:0]const u8, flags: i32, ...) i32;
extern fn open64(path: [*:0]const u8, flags: i32, ...) i32;

// 只在没有读到字节且被信号打断时重试。短读直接交给调用方，不额外等待下一块。
pub fn read_retry(fd: i32, buf: [*]u8, len: usize) isize {
    while (true) {
        const n = read(fd, buf, len);
        if (n >= 0 or errno() != eintr) return n;
    }
}

extern fn read(fd: i32, buf: [*]u8, len: usize) isize;
