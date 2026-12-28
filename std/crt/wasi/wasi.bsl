//! WASI（preview1，模块 wasi_snapshot_preview1）的系统接口：不链 C 库的 wasm32-wasi 程序里 std.crt 的 C 函数都落到这些上
//! （同 Linux 的系统调用）。签名照 WASI 的 witx（wasi-libc 的 api.h）：参数是 i32 / i64，返回 errno（0 是成功；
//! 值同 wasi-libc 的 E*，std 的 posix.bsl 认的就是这套）。

pub const Errno = u16;

// 结构（布局照 witx，小端）
pub const Iovec = struct { buf: usize, len: usize };
// filestat：dev、ino、filetype（u8）、nlink、size、atim、mtim、ctim（纳秒）
pub const Filestat = struct {
    dev: u64,
    ino: u64,
    filetype: u8,
    nlink: u64,
    size: u64,
    atim: u64,
    mtim: u64,
    ctim: u64
};
// fdstat：filetype、flags（u16）、两组权限
pub const Fdstat = struct { filetype: u8, flags: u16, rights_base: u64, rights_inheriting: u64 };
// prestat：tag（0 是目录）、名字的长度
pub const Prestat = struct { tag: u8, name_len: u32 };

// filetype
pub const ft_character_device: u8 = 2;
pub const ft_directory: u8 = 3;
pub const ft_regular_file: u8 = 4;
pub const ft_symbolic_link: u8 = 7;

pub const errno_badf: Errno = 8;
pub const errno_inval: Errno = 28;
pub const errno_noent: Errno = 44;
pub const errno_nosys: Errno = 52;
pub const errno_notcapable: Errno = 76;

@wasm_import("wasi_snapshot_preview1", "args_sizes_get") pub extern fn args_sizes_get(argc: *usize, size: *usize) Errno;
@wasm_import("wasi_snapshot_preview1", "args_get") pub extern fn args_get(argv: [*]?[*:0]u8, buf: [*]u8) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "environ_sizes_get"
) pub extern fn environ_sizes_get(count: *usize, size: *usize) Errno;
@wasm_import("wasi_snapshot_preview1", "environ_get") pub extern fn environ_get(env: [*]?[*:0]u8, buf: [*]u8) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "clock_time_get"
) pub extern fn clock_time_get(id: u32, precision: u64, time: *u64) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_close") pub extern fn fd_close(fd: u32) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_fdstat_get") pub extern fn fd_fdstat_get(fd: u32, out: *Fdstat) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "fd_fdstat_set_flags"
) pub extern fn fd_fdstat_set_flags(fd: u32, flags: u16) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_filestat_get") pub extern fn fd_filestat_get(fd: u32, out: *Filestat) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "fd_filestat_set_size"
) pub extern fn fd_filestat_set_size(fd: u32, size: u64) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_sync") pub extern fn fd_sync(fd: u32) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_prestat_get") pub extern fn fd_prestat_get(fd: u32, out: *Prestat) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "fd_prestat_dir_name"
) pub extern fn fd_prestat_dir_name(fd: u32, path: [*]u8, len: usize) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_read") pub extern fn fd_read(
    fd: u32, iovs: [*]const Iovec, count: usize, nread: *usize
) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_write") pub extern fn fd_write(
    fd: u32, iovs: [*]const Iovec, count: usize, nwritten: *usize
) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_pread") pub extern fn fd_pread(
    fd: u32, iovs: [*]const Iovec, count: usize, off: u64, nread: *usize
) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_pwrite") pub extern fn fd_pwrite(
    fd: u32, iovs: [*]const Iovec, count: usize, off: u64, nwritten: *usize
) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_seek") pub extern fn fd_seek(fd: u32, off: i64, whence: u8, out: *u64) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_readdir") pub extern fn fd_readdir(
    fd: u32, buf: [*]u8, len: usize, cookie: u64, used: *usize
) Errno;
@wasm_import("wasi_snapshot_preview1", "fd_renumber") pub extern fn fd_renumber(from: u32, to: u32) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "path_create_directory"
) pub extern fn path_create_directory(fd: u32, path: [*]const u8, len: usize) Errno;
@wasm_import("wasi_snapshot_preview1", "path_filestat_get") pub extern fn path_filestat_get(
    fd: u32, flags: u32, path: [*]const u8, len: usize, out: *Filestat
) Errno;
@wasm_import("wasi_snapshot_preview1", "path_filestat_set_times") pub extern fn path_filestat_set_times(
    fd: u32, flags: u32, path: [*]const u8, len: usize, atim: u64, mtim: u64, fst: u16
) Errno;
@wasm_import("wasi_snapshot_preview1", "path_open") pub extern fn path_open(
    fd: u32, dirflags: u32, path: [*]const u8, len: usize, oflags: u16, base: u64, inheriting: u64, fdflags: u16,
    out: *u32
) Errno;
@wasm_import("wasi_snapshot_preview1", "path_readlink") pub extern fn path_readlink(
    fd: u32, path: [*]const u8, len: usize, buf: [*]u8, buf_len: usize, used: *usize
) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "path_remove_directory"
) pub extern fn path_remove_directory(fd: u32, path: [*]const u8, len: usize) Errno;
@wasm_import("wasi_snapshot_preview1", "path_rename") pub extern fn path_rename(
    fd: u32, old: [*]const u8, old_len: usize, new_fd: u32, new: [*]const u8, new_len: usize
) Errno;
@wasm_import(
    "wasi_snapshot_preview1", "path_unlink_file"
) pub extern fn path_unlink_file(fd: u32, path: [*]const u8, len: usize) Errno;
@wasm_import("wasi_snapshot_preview1", "poll_oneoff") pub extern fn poll_oneoff(
    subs: *const anyopaque, events: *anyopaque, count: usize, nevents: *usize
) Errno;
@wasm_import("wasi_snapshot_preview1", "proc_exit") pub extern fn proc_exit(code: u32) noreturn;
@wasm_import("wasi_snapshot_preview1", "random_get") pub extern fn random_get(buf: [*]u8, len: usize) Errno;
@wasm_import("wasi_snapshot_preview1", "sched_yield") pub extern fn sched_yield_wasi() Errno;
