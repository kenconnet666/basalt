// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：没有终端
import .index.{Size};

pub const Before = struct { input: u32, output: u32 };

pub fn os_size() ?Size {
    return null;
}

pub fn os_size_of(b: *const Before) ?Size {
    _ = b;
    return null;
}

pub fn os_write(b: *const Before, s: []const u8) bool {
    _ = .{ b, s };
    return false;
}

pub fn os_enter(mouse: bool, tty: bool) !Before {
    _ = .{ mouse, tty };
    return error.unsupported;
}

pub fn os_leave(b: *const Before) void {
    _ = b;
}

pub const Echo = struct { input: u32 };

pub fn os_hush() ?Echo {
    return null;
}

pub fn os_unhush(b: *const Echo) void {
    _ = b;
}

pub fn os_read(b: *const Before, buf: []u8, ms: ?u32) !usize {
    _ = .{ b, buf, ms };
    return error.unsupported;
}
