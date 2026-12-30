// minidump 的系统部分：Linux、macOS 上没有这种转储（用系统的 core）

import std.core.mem;

pub fn os_collect(a: mem.Allocator, ex: usize, skip_tid: u32) !Dump {
    _ = a;
    _ = ex;
    _ = skip_tid;
    return error.unsupported;
}

pub fn os_write_file(path: []const u8, bytes: []const u8) !void {
    _ = path;
    _ = bytes;
    return error.unsupported;
}

pub fn os_install(a: mem.Allocator, dir: []const u8) !void {
    _ = a;
    _ = dir;
    return error.unsupported;
}

pub fn os_snapshot(a: mem.Allocator, pid: u32, path: []const u8, full: bool, roster: usize) !u64 {
    _ = roster;
    _ = a;
    _ = pid;
    _ = path;
    _ = full;
    return error.unsupported;
}
