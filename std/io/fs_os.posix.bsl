// 文件系统的系统部分（fs.bsl 用）：Linux、macOS、安卓（Windows 的在 fs_os.windows.bsl）

import std.core.mem;
import std.core.time;
import std.core.collections;
import std.sys.posix;

pub fn os_lock_os(f: File, kind: LockKind, wait: bool) bool {
    const op: i32 = (if (kind == .exclusive) 2 else 1) | (if (wait) 0 else 4); // LOCK_EX / LOCK_SH | LOCK_NB
    while (true) {
        if (flock(f.handle as i32, op) == 0) return true;
        if (errno() != 4) return false; // EINTR 再来
    }
}

pub fn os_sleep_thread(d: time.Duration) void {
    bs_sleep_ns(d.ns);
}

pub fn os_close_file(f: File) void {
    _ = close(f.handle as i32);
}

pub fn os_read_sync(f: File, buf: []u8) FsError!usize {
    while (true) {
        const n = read(f.handle as i32, buf.ptr, buf.len);
        if (n >= 0) return n as usize;
        if (errno() != 4) return error.read_failed;
    }
}

pub fn os_write_sync(f: File, data: []const u8) FsError!usize {
    while (true) {
        const n = write(f.handle as i32, data.ptr, data.len);
        if (n >= 0) return n as usize;
        const e = errno();
        if (e == 28) return error.no_space;
        if (e != 4) return error.write_failed;
    }
}

pub fn os_read_at_sync(f: File, buf: []u8, offset: u64) FsError!usize {
    while (true) {
        const n = posix.pread(f.handle as i32, buf.ptr, buf.len, offset as i64);
        if (n >= 0) return n as usize;
        if (errno() != 4) return error.read_failed;
    }
}

pub fn os_write_at_sync(f: File, data: []const u8, offset: u64) FsError!usize {
    while (true) {
        const n = posix.pwrite(f.handle as i32, data.ptr, data.len, offset as i64);
        if (n >= 0) return n as usize;
        const e = errno();
        if (e == 28) return error.no_space;
        if (e != 4) return error.write_failed;
    }
}

pub fn os_open_file(path: []const u8, opts: OpenOptions, overlapped: bool) FsError!File {
    _ = overlapped;
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    var flags: i32 = posix.o_cloexec;
    if (opts.read and (opts.write or opts.append)) flags |= 2 else if (opts.write or opts.append) flags |= 1; // O_RDWR / O_WRONLY（两边一样）
    if (opts.create) flags |= posix.o_creat;
    if (opts.exclusive) flags |= posix.o_excl;
    if (opts.truncate) flags |= posix.o_trunc;
    if (opts.append) flags |= posix.o_append;
    while (true) {
        const fd = open(p, flags, 0o666 as u32);
        if (fd >= 0) return File{ .handle = fd as i64 };
        const e = errno();
        if (e != 4) return posix_error(e); // EINTR：重试
    }
}

pub fn os_stat_path(path: []const u8) FsError!Stat {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    var st: BsStat = undefined;
    if (bs_stat_path(p, &st) != 0) return posix_error(errno());
    return Stat{ .size = st.size, .is_dir = st.mode & 0o170000 == 0o040000, .modified_ns = st.mtime_ns };
}

pub fn os_touch_path(path: []const u8) FsError!void {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    if (bs_touch_path(p) != 0) return posix_error(errno());
}

pub fn os_delete_path(path: []const u8) FsError!void {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    if (unlink(p) == 0) return;
    const e = errno();
    // 是目录：Linux 给 EISDIR，macOS 给 EPERM（POSIX 允许）——EPERM 时试一下 rmdir，不是目录（真的没权限）报原来的
    if (e != posix.eisdir and e != posix.eperm) return posix_error(e);
    if (rmdir(p) == 0) return;
    const d = errno();
    return posix_error(if (e == posix.eperm and d == posix.enotdir) e else d); // 目录不空报 not_empty
}

pub fn os_rename_path(from: []const u8, to: []const u8) FsError!void {
    var zf: ZPath = undefined;
    var zt: ZPath = undefined;
    const a = try z_path(from, &zf);
    const b = try z_path(to, &zt);
    if (rename(a, b) != 0) return posix_error(errno());
}

pub fn os_make_dir_path(path: []const u8) FsError!void {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    if (mkdir(p, 0o777) != 0) return posix_error(errno());
}

pub fn os_watch_open_path(path: []const u8, overlapped: bool) FsError!i64 {
    _ = path;
    _ = overlapped;
    if (posix.darwin) {
        return error.unsupported; // macOS 的文件监视（kqueue / FSEvents）还没做
    } else {
        const fd = inotify_init1(0x80000); // IN_CLOEXEC
        if (fd < 0) return posix_error(errno());
        return fd as i64;
    }
}

pub fn os_watch_add_path(fd: i64, path: []const u8) FsError!i32 {
    if (posix.darwin) {
        return error.unsupported;
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        const wd = inotify_add_watch(fd as i32, p, 0x2 | 0x40 | 0x80 | 0x100 | 0x200 | 0x400 | 0x01000000); // … | IN_ONLYDIR
        if (wd < 0) return posix_error(errno());
        return wd;
    }
}

pub fn os_watch_read_sync(h: i64, buf: []u8, recursive: bool) FsError!usize {
    _ = recursive;
    while (true) {
        const n = read(h as i32, buf.ptr, buf.len);
        if (n >= 0) return n as usize;
        if (errno() != 4) return error.read_failed;
    }
}

pub fn os_read_dir_path(a: mem.Allocator, path: []const u8) FsError![]DirEntry {
    var out: collections.List(DirEntry) = .{};
    errdefer {
        for (out.items) |e| mem.free(a, e.name);
        out.deinit(a);
    }
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    const d = bs_dir_open(p) orelse return posix_error(errno());
    defer bs_dir_close(d);
    var dir_flag: i32 = 0;
    while (bs_dir_next(d, &dir_flag)) |name| {
        var n: usize = 0;
        while (name[n] != 0) n += 1;
        const s = name[0..n];
        if (s == "." or s == "..") continue;
        const copy = mem.dupe(a, u8, s) catch return error.out_of_memory;
        out.push(a, .{ .name = copy, .is_dir = dir_flag != 0 }) catch {
            mem.free(a, copy);
            return error.out_of_memory;
        };
    }
    return out.to_owned_slice(a) catch return error.out_of_memory;
}

pub fn os_unlock_file(f: File) void {
    _ = flock(f.handle as i32, 8); // LOCK_UN
}

// ---------------------------------------------------------------- 路径和错误

const ZPath = [4096]u8;

// 以 0 结尾的副本（Linux 的系统调用要）
fn z_path(path: []const u8, buf: *ZPath) FsError![*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return error.invalid_path;
    mem.copy(buf[0..path.len], path);
    buf[path.len] = 0;
    for (path) |c| if (c == 0) return error.invalid_path;
    return buf[0..].ptr as [*:0]const u8;
}

fn posix_error(e: i32) FsError {
    if (e == posix.enoent) return error.not_found;
    if (e == posix.eperm or e == posix.eacces) return error.access_denied;
    if (e == posix.enotempty) return error.not_empty;
    if (e == posix.eexist) return error.already_exists;
    if (e == posix.eisdir) return error.is_dir;
    if (e == posix.enotdir) return error.not_dir;
    if (e == posix.enospc) return error.no_space;
    if (e == posix.enametoolong or e == posix.einval) return error.invalid_path;
    return error.read_failed;
}

// stat / 目录 / 睡眠经运行时（basalt_rt.h 的 bs_stat_path 这些）：struct stat、dirent、timespec 的样子随系统、架构、C 库变，
// 运行时用 C 库自己的头文件（按 64 位的 off_t / time_t 编），这边只看规整好的字段
const BsStat = struct { size: u64, mtime_ns: i64, mode: u32, reserved: u32 };
extern fn flock(fd: i32, op: i32) i32;
extern fn bs_stat_path(path: [*:0]const u8, out: *BsStat) i32;
extern fn bs_touch_path(path: [*:0]const u8) i32;
extern fn bs_dir_open(path: [*:0]const u8) ?*anyopaque;
extern fn bs_dir_next(d: *anyopaque, is_dir: *i32) ?[*:0]const u8;
extern fn bs_dir_close(d: *anyopaque) void;
extern fn bs_sleep_ns(ns: u64) void;
extern fn open(path: [*:0]const u8, flags: i32, ...) i32;
extern fn close(fd: i32) i32;
extern fn read(fd: i32, buf: [*]u8, n: usize) isize;
extern fn write(fd: i32, data: [*]const u8, n: usize) isize;
extern fn unlink(path: [*:0]const u8) i32;
extern fn rmdir(path: [*:0]const u8) i32;
extern fn rename(from: [*:0]const u8, to: [*:0]const u8) i32;
extern fn mkdir(path: [*:0]const u8, mode: u32) i32;
extern fn inotify_init1(flags: i32) i32;
extern fn inotify_add_watch(fd: i32, path: [*:0]const u8, mask: u32) i32;
