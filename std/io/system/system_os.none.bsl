// 没有系统的目标（网页里的 wasm、WASI、单片机）：什么都问不到
import std.core.mem;
import std.core.time.{Duration};

pub fn os_memory() !Memory { return error.unsupported; }
pub fn os_cpu_time() !CpuTime { return error.unsupported; }
pub fn os_uptime() !Duration { return error.unsupported; }

pub fn os_hostname(a: mem.Allocator) ![]u8 {
    _ = a;
    return error.unsupported;
}

pub fn os_disk_space(a: mem.Allocator, path: []const u8) !DiskSpace {
    _ = .{ a, path };
    return error.unsupported;
}

pub fn os_program_path(a: mem.Allocator, pid: u32) ![]u8 {
    _ = .{ a, pid };
    return error.unsupported;
}

pub fn os_kill(pid: u32) !void {
    _ = pid;
    return error.unsupported;
}

pub fn os_processes(@arena a: mem.Allocator) ![]Process {
    _ = a;
    return error.unsupported;
}
