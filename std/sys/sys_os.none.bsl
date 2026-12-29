// 没有系统的目标（网页里的 wasm32-none、wasm64-none、Cortex-M）上 std.sys 要的那几样：只有一个线程、没有文件和动态库。
// 有了它 std.heap、容器这些编得过；真要系统的（载动态库）报没有

import builtin;

pub fn os_yield() void {}

const wasm = builtin.arch == "wasm32" or builtin.arch == "wasm64";
extern fn basalt_random(buf: [*]u8, n: usize) void; // 网页给的（std/wasm/page.js：crypto.getRandomValues）

pub fn os_random(buf: [*]u8, n: usize) isize {
    if (!wasm) return -1; // Cortex-M：随机数发生器各家芯片不一样，自己给
    basalt_random(buf, n);
    return n as isize;
}

pub const os_poll_in: i16 = 1;
pub const os_poll_out: i16 = 4;

pub fn os_poll_one(fd: i64, events: i16, timeout_ms: i32) i32 {
    _ = fd;
    _ = events;
    _ = timeout_ms;
    return -1;
}

pub fn os_lib_open(path: []const u8) !*anyopaque {
    _ = path;
    return error.unsupported;
}

pub fn os_lib_error(buf: []u8) []const u8 {
    _ = buf;
    return "this target has no dynamic libraries";
}

pub fn os_lib_program() ?*anyopaque {
    return null;
}

pub fn os_lib_symbol(h: *anyopaque, name: [:0]const u8) ?*anyopaque {
    _ = h;
    _ = name;
    return null;
}

pub fn os_lib_close(h: *anyopaque) void {
    _ = h;
}
