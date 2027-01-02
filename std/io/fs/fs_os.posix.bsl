// 文件系统的系统部分（fs.bsl 用）：Linux、macOS、安卓（Windows 的在 fs_os.windows.bsl）

import std.core.c.{span};
import std.core.mem;
import std.core.time;
import std.core.collections;
import std.sys.{poll_one};
import std.sys.posix;

pub fn os_lock_os(f: File, kind: LockKind, wait: bool) !bool {
    const op: i32 = (if (kind == .exclusive) 2 else 1) | (if (wait) 0 else 4); // LOCK_EX / LOCK_SH | LOCK_NB
    while (true) {
        if (flock(f.handle as i32, op) == 0) return true;
        const e = errno();
        if (e == posix.eagain) return false; // 别人占着（wait 是 false 时）
        if (e != posix.eintr) return posix_error(e);
    }
}

pub fn os_sync_file(f: File) !void {
    while (posix.sync_file(f.handle as i32) != 0) {
        const e = errno();
        if (e != posix.eintr) return if (e == posix.enospc) error.no_space else error.write_failed;
    }
}

pub fn os_sync_dir(path: []const u8) !void {
    const f = try os_open_file(path, .{}, false);
    defer os_close_file(f);
    while (posix.sync_file(f.handle as i32) != 0) {
        const e = errno();
        if (e == posix.eintr) continue;
        if (e == posix.enospc) return error.no_space;
        if (e == 5) return error.write_failed; // EIO
        return; // 别的是文件系统不认（网络盘、共享文件夹）：它们自己管
    }
}

pub fn os_file_len(f: File) !u64 {
    const n = posix.file_len(f.handle as i32);
    return if (n < 0) posix_error(errno()) else n as u64;
}

pub fn os_set_file_len(f: File, n: u64) !void {
    if (posix.set_file_len(f.handle as i32, n as i64) != 0) return posix_error(errno());
}

pub fn os_sleep_thread(d: time.Duration) void {
    posix.sleep_ns(d.ns);
}

pub fn os_close_file(f: File) void {
    _ = close(f.handle as i32);
}

pub fn os_read_sync(f: File, buf: []u8) !usize {
    const n = posix.read_retry(f.handle as i32, buf.ptr, buf.len);
    if (n < 0) return if (posix.hung_up(f.handle as i32, errno())) 0 else error.read_failed;
    return n as usize;
}

pub fn os_write_sync(f: File, data: []const u8) !usize {
    while (true) {
        const n = write(f.handle as i32, data.ptr, data.len);
        if (n >= 0) return n as usize;
        const e = errno();
        if (e == 28) return error.no_space;
        if (e == posix.epipe) return error.broken_pipe; // 读的那头关了（SIGPIPE 不杀进程：std.diag.runtime.crash）
        if (e != 4) return error.write_failed;
    }
}

pub fn os_read_at_sync(f: File, buf: []u8, offset: u64) !usize {
    while (true) {
        const n = posix.pread(f.handle as i32, buf.ptr, buf.len, offset as i64);
        if (n >= 0) return n as usize;
        if (errno() != 4) return error.read_failed;
    }
}

pub fn os_write_at_sync(f: File, data: []const u8, offset: u64) !usize {
    while (true) {
        const n = posix.pwrite(f.handle as i32, data.ptr, data.len, offset as i64);
        if (n >= 0) return n as usize;
        const e = errno();
        if (e == 28) return error.no_space;
        if (e != 4) return error.write_failed;
    }
}

pub fn os_open_file(path: []const u8, opts: OpenOptions, overlapped: bool) !File {
    _ = overlapped;
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    var flags: i32 = posix.o_cloexec;
    flags |= if (opts.read and (opts.write or opts.append)) posix.o_rdwr
        else if (opts.write or opts.append) posix.o_wronly
        else posix.o_rdonly; // WASI 的只读不是 0
    if (opts.create) flags |= posix.o_creat;
    if (opts.exclusive) flags |= posix.o_excl;
    if (opts.truncate) flags |= posix.o_trunc;
    if (opts.append) flags |= posix.o_append;
    while (true) {
        const fd = posix.open(p, flags, if (opts.executable) 0o777 else 0o666);
        if (fd >= 0) return File{ .handle = fd as i64 };
        const e = errno();
        if (e != 4) return posix_error(e); // EINTR：重试
    }
}

pub fn os_stat_path(path: []const u8) !Stat {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    var st: posix.Stat = undefined;
    if (posix.stat_path(p, &st) != 0) return posix_error(errno());
    return Stat{ .size = st.size, .is_dir = st.mode & 0o170000 == 0o040000, .modified_ns = st.mtime_ns };
}

pub fn os_touch_path(path: []const u8, at: ?i64) !void {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    if (posix.touch_path(p, if (at) |*ns| ns else null) != 0) return posix_error(errno());
}

pub fn os_delete_path(path: []const u8) !void {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    if (unlink(p) == 0) return;
    const e = errno();
    // 是目录：Linux 给 EISDIR，macOS 给 EPERM（POSIX 允许），Windows 上的 wasmtime 给 EACCES——这两个时试一下 rmdir，不是目录（真的没权限）报原来的
    if (e != posix.eisdir and e != posix.eperm and e != posix.eacces) return posix_error(e);
    if (rmdir(p) == 0) return;
    const d = errno();
    return posix_error(if (e != posix.eisdir and d == posix.enotdir) e else d); // 目录不空报 not_empty
}

pub fn os_rename_path(from: []const u8, to: []const u8) !void {
    var zf: ZPath = undefined;
    var zt: ZPath = undefined;
    const a = try z_path(from, &zf);
    const b = try z_path(to, &zt);
    if (rename(a, b) != 0) return posix_error(errno());
}

// 回收站：POSIX 这边的做法在 index.bsl 的 trash_path 里（XDG 的规范、macOS 的 ~/.Trash），不经这里
pub fn os_trash_path(path: []const u8) !void {
    _ = path;
    return error.unsupported;
}

pub fn os_make_dir_path(path: []const u8) !void {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    if (mkdir(p, 0o777) != 0) return posix_error(errno());
}

pub fn os_watch_open_path(path: []const u8) !i64 {
    if (posix.darwin) { // FSEvents：管道的读端在 watch_events.macos.bsl 里建，这里只看它是不是个目录
        var z: ZPath = undefined;
        const d = posix.dir_open(try z_path(path, &z)) ?? return posix_error(errno());
        posix.dir_close(d);
        return -1;
    } else {
        _ = path;
        const fd = inotify_init1(0x80000); // IN_CLOEXEC
        if (fd < 0) return posix_error(errno());
        return fd as i64;
    }
}

// Windows 才要：inotify 加上监视（watch_events.posix.bsl）就开始记了
pub fn os_watch_begin(h: i64, buf: []u8, recursive: bool) !usize {
    _ = h;
    _ = buf;
    _ = recursive;
    return 0;
}

pub fn os_watch_add_path(fd: i64, path: []const u8) !i32 {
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

pub fn os_watch_read_sync(h: i64, buf: []u8, recursive: bool, within: ?time.Duration) !usize {
    _ = recursive;
    if (within) |d| if (poll_one(h, 0x1, (d.ns / 1_000_000) as i32) == 0) return error.timed_out; // POLLIN
    return os_read_sync(.{ .handle = h }, buf);
}

pub fn os_read_dir_path(a: mem.Allocator, path: []const u8) ![]DirEntry {
    var out = collections.List(DirEntry).init(a);
    errdefer {
        for e in out.items { mem.free(a, e.name); }
        out.deinit();
    }
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    const d = posix.dir_open(p) ?? return posix_error(errno());
    defer posix.dir_close(d);
    var dir_flag: i32 = 0;
    while (posix.dir_next(d, &dir_flag)) |name| {
        const s = span(name);
        if (s == "." or s == "..") continue;
        const copy = mem.dupe(a, u8, s);
        out.push(.{ .name = copy, .is_dir = dir_flag != 0 });
    }
    const e = errno();
    if (e != 0) return posix_error(e);
    return out.to_owned_slice();
}

pub fn os_real_path(a: mem.Allocator, path: []const u8) ![]u8 {
    var z: ZPath = undefined;
    const p = try z_path(path, &z);
    var out: [4096]u8 = undefined;
    const n = posix.real_path(p, &out);
    if (n < 0) return posix_error(errno());
    return mem.dupe(a, u8, out[0 .. n as usize]);
}

pub fn os_unlock_file(f: File) void {
    _ = flock(f.handle as i32, 8); // LOCK_UN
}

// ---------------------------------------------------------------- 路径和错误

const ZPath = [4096]u8;

// 以 0 结尾的副本（Linux 的系统调用要）
fn z_path(path: []const u8, buf: *ZPath) ![*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return error.invalid_path;
    mem.copy(buf[0..path.len], path);
    buf[path.len] = 0;
    for c in path { if (c == 0) return error.invalid_path; }
    return buf[0..].ptr as [*:0]const u8;
}

fn posix_error(e: i32) anyerror {
    if (e == posix.enoent) return error.not_found;
    if (e in .{ posix.eperm, posix.eacces, posix.enotcapable }) return error.access_denied;
    if (e == posix.enotempty) return error.not_empty;
    if (e == posix.eexist) return error.already_exists;
    if (e == posix.eisdir) return error.is_dir;
    if (e == posix.enotdir) return error.not_dir;
    if (e == posix.enospc) return error.no_space;
    if (e == posix.enametoolong or e == posix.einval) return error.invalid_path;
    return error.read_failed;
}

extern fn flock(fd: i32, op: i32) i32;
extern fn close(fd: i32) i32;
extern fn write(fd: i32, data: [*]const u8, n: usize) isize;
extern fn unlink(path: [*:0]const u8) i32;
extern fn rmdir(path: [*:0]const u8) i32;
extern fn rename(from: [*:0]const u8, to: [*:0]const u8) i32;
extern fn mkdir(path: [*:0]const u8, mode: u32) i32;
extern fn inotify_init1(flags: i32) i32;
extern fn inotify_add_watch(fd: i32, path: [*:0]const u8, mask: u32) i32;

// 只读地映射前 n 个字节；文件能马上关
pub fn os_map_file(f: File, n: usize) ![*]const u8 {
    if (f.handle < 0 or f.handle > 0x7fff_ffff) return error.unsupported; // 模拟的 Io 的句柄
    const at = posix.mmap(null, n, 1, 2, f.handle as i32, 0); // PROT_READ、MAP_PRIVATE
    if (at == 0 or at == ~(0 as usize)) return posix_error(errno());
    return #ptr_from_int([*]const u8, at);
}

pub fn os_unmap_file(bytes: []const u8) void {
    _ = posix.munmap(#int_from_ptr(bytes.ptr), bytes.len);
}
