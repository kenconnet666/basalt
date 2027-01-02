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

// 收发没成是因为这头正被别的线程关着：这里给的是 0、EPIPE，不用另外认
pub fn sock_closing() bool {
    return false;
}

pub fn sock_unlistened() bool {
    return false;
}

pub fn sock_error_code(e: i32) anyerror {
    _ = e;
    return error.unsupported;
}

// 组播的选项号，IPv4 的（IPPROTO_IP 底下）、IPv6 的（IPPROTO_IPV6 底下）各一套：从哪块网卡发、走几跳、自己收不收得到、加入、离开
pub const cast4: [5]i32 = .{ 0, 0, 0, 0, 0 };
pub const cast6: [5]i32 = .{ 0, 0, 0, 0, 0 };
/// 让发广播的选项：在哪一层、第几个
pub const broadcast_opt: [2]i32 = .{ 0, 0 };

// 绑端口以前：几个程序共用这个端口（组播的，每个都收得到）
pub fn sock_share_port(s: Socket) void {
    var one: i32 = 1;
    _ = .{ s, &one };
}

// 加入组播组的时候：只收自己加入了的。Linux 默认连这台机器上别人加入的也给（绑所有地址的那种套接字），离开了跟没离开一样
pub fn sock_only_joined(s: Socket, v6: bool) void {
    _ = .{ s, v6 };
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
