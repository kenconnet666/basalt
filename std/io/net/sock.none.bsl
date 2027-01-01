// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：没有套接字（网页里的请求经页面给的函数）
import std.core.collections.{RawList};
import std.core.mem;

pub const sock_stream: i32 = 1;

pub const sock_dgram: i32 = 2;

pub const af_inet6: i32 = 23;

pub const sun_path_max: usize = 108;

pub fn sock_set_family(b: []u8, family: u16, len: u8) void {
    _ = b;
    _ = family;
    _ = len;
}

pub fn sock_family(b: *const [28]u8) u16 {
    _ = b;
    return 0;
}

pub fn sock_open(af: i32, kind: i32, proto: i32) !Socket {
    _ = af;
    _ = kind;
    _ = proto;
    return error.unsupported;
}

pub fn sock_close(s: Socket) void {
    _ = s;
}

pub fn sock_bind(s: Socket, sa: *const anyopaque, len: i32) i32 {
    _ = s;
    _ = sa;
    _ = len;
    return -1;
}

pub fn sock_listen(s: Socket, backlog: i32) i32 {
    _ = s;
    _ = backlog;
    return -1;
}

pub fn sock_connect(s: Socket, sa: *const anyopaque, len: i32) i32 {
    _ = s;
    _ = sa;
    _ = len;
    return -1;
}

pub fn sock_set_nonblock(s: Socket, on: bool) void {
    _ = s;
    _ = on;
}

pub fn sock_finish_writing(s: Socket) void {
    _ = s;
}

pub fn sock_abort(s: Socket) void {
    _ = s;
}

pub fn sock_would_block() bool {
    return false;
}

pub fn sock_held_error(s: Socket) i32 {
    _ = s;
    return 0;
}

pub fn sock_accept(s: Socket) i64 {
    _ = s;
    return -1;
}

pub fn sock_recv(s: Socket, buf: [*]u8, n: usize) isize {
    _ = s;
    _ = buf;
    _ = n;
    return -1;
}

pub fn sock_send(s: Socket, data: [*]const u8, n: usize) isize {
    _ = s;
    _ = data;
    _ = n;
    return -1;
}

pub fn sock_sendto(s: Socket, data: [*]const u8, n: usize, to: *const [28]u8, tolen: i32) isize {
    _ = s;
    _ = data;
    _ = n;
    _ = to;
    _ = tolen;
    return -1;
}

pub fn sock_recvfrom(s: Socket, buf: [*]u8, n: usize, from: *[28]u8) isize {
    _ = s;
    _ = buf;
    _ = n;
    _ = from;
    return -1;
}

pub fn sock_setsockopt(s: Socket, level: i32, name: i32, val: *const anyopaque, len: i32) i32 {
    _ = s;
    _ = level;
    _ = name;
    _ = val;
    _ = len;
    return -1;
}

pub fn sock_getsockname(s: Socket, b: *[28]u8) i32 {
    _ = s;
    _ = b;
    return -1;
}

pub fn sock_getpeername(s: Socket, b: *[28]u8) i32 {
    _ = s;
    _ = b;
    return -1;
}

pub fn sock_error() i32 {
    return -1;
}

pub fn sock_not_ready(s: Socket) bool {
    _ = s;
    return false;
}

pub fn sock_interrupted() bool {
    return false;
}

pub fn sock_error_code(e: i32) anyerror {
    _ = e;
    return error.unsupported;
}

pub fn sock_udp_setup(s: Socket) void {
    _ = s;
}

pub fn sock_listen_setup(s: Socket) void {
    _ = s;
}

pub fn sock_lookup(a: mem.Allocator, name: *const [256]u8, port: u16, out: *RawList(Address)) !void {
    _ = a;
    _ = name;
    _ = port;
    _ = out;
    return error.unsupported;
}
