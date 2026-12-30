// 没有系统的目标（网页里的 wasm、单片机）：没有可执行文件可读，栈由页面、调试器那边认

import std.core.mem;

pub fn os_main_base() ?u64 {
    return null;
}

pub fn os_shared_image(pc: u64, buffer: []u8) ?Mapping {
    _ = .{ pc, buffer };
    return null;
}

pub fn os_describe(a: mem.Allocator, pc: usize, out: []u8) bool {
    _ = .{ a, pc, out };
    return false;
}

pub fn os_read_exe(a: mem.Allocator) ?[]u8 {
    _ = a;
    return null;
}

pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    _ = .{ a, path };
    return null;
}

pub fn os_exe_path(a: mem.Allocator) ?[]u8 {
    _ = a;
    return null;
}
