// minidump 的系统部分：Windows 以外没有这种转储（Linux、macOS 用系统的 core；网页、单片机没有别的进程）

import std.core.mem;

pub fn os_collect(@arena a: mem.Allocator, ex: usize, skip_tid: u32) !Dump {
    _ = .{ a, ex, skip_tid };
    return error.unsupported;
}

pub fn os_write_file(path: []const u8, bytes: []const u8) !void {
    _ = .{ path, bytes };
    return error.unsupported;
}

pub fn os_install(a: mem.Allocator, dir: []const u8) !void {
    _ = .{ a, dir };
    return error.unsupported;
}

pub fn os_snapshot(@arena a: mem.Allocator, pid: u32, path: []const u8, full: bool, roster: usize) !u64 {
    _ = .{ a, pid, path, full, roster };
    return error.unsupported;
}
