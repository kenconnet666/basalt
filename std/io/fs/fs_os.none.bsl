// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）上文件的那些：没有文件，都报 unsupported；写标准输出、标准错误经运行时（index.bsl），不走这里
import std.core.mem;
import std.core.time;
import .index.{DirEntry, File, LockKind, OpenOptions, Stat};

pub fn os_lock_os(f: File, kind: LockKind, wait: bool) !bool {
    _ = f;
    _ = kind;
    _ = wait;
    return error.unsupported;
}

pub fn os_sync_file(f: File) !void {
    _ = f;
    return error.unsupported;
}

pub fn os_sync_dir(path: []const u8) !void {
    _ = path;
    return error.unsupported;
}

pub fn os_file_len(f: File) !u64 {
    _ = f;
    return error.unsupported;
}

pub fn os_set_file_len(f: File, n: u64) !void {
    _ = f;
    _ = n;
    return error.unsupported;
}

pub fn os_sleep_thread(d: time.Duration) void {
    _ = d;
}

pub fn os_close_file(f: File) void {
    _ = f;
}

pub fn os_read_sync(f: File, buf: []u8) !usize {
    _ = f;
    _ = buf;
    return error.unsupported;
}

pub fn os_write_sync(f: File, data: []const u8) !usize {
    _ = f;
    _ = data;
    return error.unsupported;
}

pub fn os_read_at_sync(f: File, buf: []u8, offset: u64) !usize {
    _ = f;
    _ = buf;
    _ = offset;
    return error.unsupported;
}

pub fn os_write_at_sync(f: File, data: []const u8, offset: u64) !usize {
    _ = f;
    _ = data;
    _ = offset;
    return error.unsupported;
}

pub fn os_open_file(path: []const u8, opts: OpenOptions, overlapped: bool) !File {
    _ = path;
    _ = opts;
    _ = overlapped;
    return error.unsupported;
}

pub fn os_stat_path(path: []const u8) !Stat {
    _ = path;
    return error.unsupported;
}

pub fn os_touch_path(path: []const u8, at: ?i64) !void {
    _ = .{ path, at };
    return error.unsupported;
}

pub fn os_delete_path(path: []const u8) !void {
    _ = path;
    return error.unsupported;
}

pub fn os_rename_path(from: []const u8, to: []const u8) !void {
    _ = from;
    _ = to;
    return error.unsupported;
}

pub fn os_trash_path(path: []const u8) !void {
    _ = path;
    return error.unsupported;
}

pub fn os_make_dir_path(path: []const u8) !void {
    _ = path;
    return error.unsupported;
}

pub fn os_watch_open_path(path: []const u8) !i64 {
    _ = path;
    return error.unsupported;
}

pub fn os_watch_add_path(fd: i64, path: []const u8) !i32 {
    _ = fd;
    _ = path;
    return error.unsupported;
}

pub fn os_watch_read_sync(h: i64, buf: []u8, recursive: bool, within: ?time.Duration) !usize {
    _ = within;
    _ = h;
    _ = buf;
    _ = recursive;
    return error.unsupported;
}

pub fn os_watch_begin(h: i64, buf: []u8, recursive: bool) !usize {
    _ = h;
    _ = buf;
    _ = recursive;
    return error.unsupported;
}

pub fn os_read_dir_path(a: mem.Allocator, path: []const u8) ![]DirEntry {
    _ = a;
    _ = path;
    return error.unsupported;
}

pub fn os_real_path(a: mem.Allocator, path: []const u8) ![]u8 {
    _ = a;
    _ = path;
    return error.unsupported;
}

pub fn os_unlock_file(f: File) void {
    _ = f;
}

pub fn os_map_file(f: File, n: usize) ![*]const u8 {
    _ = f;
    _ = n;
    return error.unsupported;
}

pub fn os_unmap_file(bytes: []const u8) void {
    _ = bytes;
}
