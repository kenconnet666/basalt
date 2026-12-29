// std.sys 的系统部分（index.bsl 用）：Linux、macOS、安卓（Windows 的在 sys_os.windows.bsl）

import std.core.c;
import .posix;

pub fn os_yield() void {
    _ = sched_yield();
}

// 拿 n 个随机字节：拿到的个数（被信号打断时是 0），失败是负的
pub fn os_random(buf: [*]u8, n: usize) isize {
    return posix.random(buf, n);
}

pub const os_poll_in: i16 = 1; // POLLIN
pub const os_poll_out: i16 = 4; // POLLOUT

pub fn os_poll_one(fd: i64, events: i16, timeout_ms: i32) i32 {
    var p = PollFd{ .fd = fd as i32, .events, .revents = 0 };
    while (true) {
        const r = poll(&p, 1, timeout_ms);
        if (r >= 0) return if (r == 0) 0 else p.revents as i32;
        if (posix.errno() != posix.eintr) return -1; // EINTR：再等
    }
}

const PollFd = struct { fd: i32, events: i16, revents: i16 }; // struct pollfd

// dlopen 带 RTLD_NOW：缺符号这时就报（依赖照 RUNPATH / LD_LIBRARY_PATH 找）
pub fn os_lib_open(path: []const u8) !*anyopaque {
    var z: [2048]u8 = undefined;
    for b, i in path, [0..) { z[i] = b; }
    z[path.len] = 0;
    return dlopen(&z, 2) ?? return error.not_found;
}

pub fn os_lib_program() ?*anyopaque {
    return dlopen(null, 2);
}

// 上一次载失败的原因：dlerror 的说明（缺哪个依赖的库、哪个符号）
pub fn os_lib_error(buf: []u8) []const u8 {
    _ = buf;
    const e = dlerror() ?? return "";
    return c.span(e);
}

pub fn os_lib_symbol(h: *anyopaque, name: [:0]const u8) ?*anyopaque {
    return dlsym(h, name.ptr);
}

pub fn os_lib_close(h: *anyopaque) void {
    _ = dlclose(h);
}

extern fn sched_yield() i32;
extern fn poll(fds: *PollFd, n: usize, timeout: i32) i32; // nfds_t 是 unsigned long
extern fn dlopen(name: ?[*]const u8, flags: i32) ?*anyopaque;
extern fn dlsym(h: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn dlclose(h: *anyopaque) i32;
extern fn dlerror() ?[*:0]const u8;
