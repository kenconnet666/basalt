// 套接字的系统调用（net.bsl 用）：Linux、macOS、安卓的 BSD 套接字（Windows 的在 sock.windows.bsl）

import builtin;
import std.core.mem;
import std.sys.{yield_cpu};
import std.sys.posix;
import std.core.collections.{RawList};

pub const sock_stream: i32 = posix.sock_stream; // MIPS 上不一样
pub const sock_dgram: i32 = posix.sock_dgram;
pub const af_inet6: i32 = if (posix.darwin) 30 else 10;
pub const sun_path_max: usize = if (posix.darwin) 104 else 108; // sockaddr_un 的 sun_path

// sockaddr 开头：Linux 是本机字节序的 u16 地址族；macOS（BSD）是一字节的长度（sin_len）、一字节的地址族
// （2026-12-13 修的：以前照 Linux 填，macOS 上绑、连、查端口都不对）
pub fn sock_set_family(b: []u8, family: u16, len: u8) void {
    if (posix.darwin) {
        b[0] = len;
        b[1] = family as u8;
    } else {
        mem.write(u16, b.ptr, family, mem.native);
    }
}

pub fn sock_family(b: *const [28]u8) u16 {
    return if (posix.darwin) (b[1] as u16) else mem.read(u16, b, mem.native);
}

pub fn sock_open(af: i32, kind: i32, proto: i32) !Socket {
    const s = posix_socket(af, kind | posix.sock_cloexec, proto);
    if (s < 0) return sock_error_code(posix.errno());
    posix.after_socket(s); // macOS：补 CLOEXEC、SO_NOSIGPIPE
    return Socket{ .handle = s as i64 };
}

// 别的线程正阻塞在它上面收、等连进来的：光关句柄叫不醒它们，先断开（Windows 上关就叫得醒）。没有人等就不断开：断的是
// 套接字本身，不是这个句柄——一头交给了子进程、这边关掉自己那份的（debugserver、inetd 那样的），孩子那头不能跟着断。
// 先写下正在关、再看有没有人等：反过来的话，看完才登记、睡进去的那个永远没人叫（2027-01-02，几万次里有一次）
pub fn sock_close(s: Socket) void {
    const n = waited_on(s);
    const before = #atomic_rmw(n, .add, one_closing, .seq_cst);
    if (before % one_closing != 0) sock_abort(s);
    _ = posix_close(s.handle as i32);
    _ = #atomic_rmw(n, .sub, one_closing, .seq_cst);
}

// 每个句柄上阻塞着几个线程（低 16 位）、正有几个在关它（高 16 位）。号大过表的折回来：撞上了顶多是多断开一次
var waiting: [1024]u32 = #zero([1024]u32);
const one_closing: u32 = 1 << 16;

fn waited_on(s: Socket) *u32 {
    return &waiting[(s.handle as u32) % waiting.len];
}

// 阻塞地做一次 call，记着有人等在 s 上；errno 照 call 留下的。正有人在关：等它关完再做，马上就知道句柄没了
fn while_waiting(s: Socket, call: $F) isize {
    const n = waited_on(s);
    while (true) {
        const now = #atomic_load(n, .seq_cst);
        if (now >= one_closing) yield_cpu()
        else if (#atomic_cmpxchg_weak(n, now, now + 1, .seq_cst, .relaxed) == null) break;
    }
    defer _ = #atomic_rmw(n, .sub, 1, .seq_cst);
    return call();
}

pub fn sock_bind(s: Socket, sa: *const anyopaque, len: i32) i32 {
    return posix_bind(s.handle as i32, sa, len as u32);
}

pub fn sock_listen(s: Socket, backlog: i32) i32 {
    return posix_listen(s.handle as i32, backlog);
}

pub fn sock_connect(s: Socket, sa: *const anyopaque, len: i32) i32 {
    return posix_connect(s.handle as i32, sa, len as u32);
}

// 收、发、连不等着（没有就 sock_would_block）；限时地连、发用，用完换回来
pub fn sock_set_nonblock(s: Socket, on: bool) void {
    posix.set_nonblock(s.handle as i32, on);
}

pub fn sock_finish_writing(s: Socket) void {
    _ = posix_shutdown(s.handle as i32, 1); // SHUT_WR
}

pub fn sock_abort(s: Socket) void {
    _ = posix_shutdown(s.handle as i32, 2); // SHUT_RDWR：正等着的收到结束、发的报 EPIPE
}

// 不等的那次没有马上做完：EAGAIN，connect 是 EINPROGRESS（被信号打断的也一样：接着在连）
pub fn sock_would_block() bool {
    return posix.errno() in .{ posix.eagain, posix.einprogress, 4 };
}

// 收发没成是因为套接字设成了不等的（在等着的套接字上设了 SO_RCVTIMEO 的到时间也是 EAGAIN，那是真的到时间了）
pub fn sock_not_ready(s: Socket) bool {
    return posix.errno() == posix.eagain and posix.is_nonblock(s.handle as i32);
}

// 攒着的错（connect 有了结果时：0 是连上了）
pub fn sock_held_error(s: Socket) i32 {
    return posix.socket_error(s.handle as i32);
}

// 连进来的套接字（带 CLOEXEC）；出错是负的。事件循环用过的监听套接字设成了不等的：没有人连时在这里等
pub fn sock_accept(s: Socket) i64 {
    const fd = s.handle as i32;
    while (true) {
        const got = while_waiting(s, || => posix.accept_cloexec(fd) as isize) as i32;
        if (got >= 0) {
            if (posix.darwin) posix.set_nonblock(got, false); // BSD 上接来的跟着监听的那个
            return got as i64;
        }
        if (posix.errno() != posix.eagain) return -1;
        var p = PollFd{ .fd, .events = 1, .revents = 0 }; // POLLIN
        _ = while_waiting(s, || => poll(&p, 1, -1) as isize);
    }
}

const PollFd = struct { fd: i32, events: i16, revents: i16 };
extern fn poll(fds: *PollFd, n: usize, timeout: i32) i32; // nfds_t 是 unsigned long

pub fn sock_recv(s: Socket, buf: [*]u8, n: usize) isize {
    return while_waiting(s, || => posix_recv(s.handle as i32, buf, n, 0));
}

// 对面关了不发 SIGPIPE（MSG_NOSIGNAL；macOS 在套接字上设了 SO_NOSIGPIPE）
pub fn sock_send(s: Socket, data: [*]const u8, n: usize) isize {
    return while_waiting(s, || => posix_send(s.handle as i32, data, n, posix.msg_nosignal));
}

pub fn sock_sendto(s: Socket, data: [*]const u8, n: usize, to: *const [28]u8, tolen: i32) isize {
    return while_waiting(s, || => posix_sendto(s.handle as i32, data, n, 0, to, tolen as u32));
}

pub fn sock_recvfrom(s: Socket, buf: [*]u8, n: usize, from: *[28]u8) isize {
    var len: u32 = 28;
    return while_waiting(s, || => posix_recvfrom(s.handle as i32, buf, n, 0, from, &len));
}

pub fn sock_setsockopt(s: Socket, level: i32, name: i32, val: *const anyopaque, len: i32) i32 {
    return posix_setsockopt(s.handle as i32, level, name, val, len as u32);
}

pub fn sock_getsockname(s: Socket, b: *[28]u8) i32 {
    var len: u32 = 28;
    return posix_getsockname(s.handle as i32, b, &len);
}

pub fn sock_getpeername(s: Socket, b: *[28]u8) i32 {
    var len: u32 = 28;
    return posix_getpeername(s.handle as i32, b, &len);
}

pub fn sock_error() i32 {
    return posix.errno();
}

// EINTR：被信号打断了，调用方再来一次
pub fn sock_interrupted() bool {
    return posix.errno() == 4;
}

// 收发没成是因为这头正被别的线程关着：这里给的是 0、EPIPE，不用另外认
pub fn sock_closing() bool {
    return false;
}

// accept 没成是因为等的时候别的线程把监听关了（shutdown 叫醒的）：Linux 说 EINVAL。macOS 说 ECONNABORTED——它的 accept 只在监听
// 自己关了的时候给这个（XNU 的 uipc_syscalls.c），不是 Linux 那样“来的那个人又走了”；当成走了一个人接着接，就一直空转
pub fn sock_unlistened() bool {
    return posix.errno() == (if (posix.darwin) posix.econnaborted else 22);
}

// errno → anyerror
pub fn sock_error_code(e: i32) anyerror {
    if (e == 9) return error.closed; // EBADF：这头关了
    if (e == posix.econnrefused) return error.connection_refused;
    if (e == posix.econnreset or e == posix.epipe or e == posix.econnaborted) return error.connection_reset;
    if (e == posix.eaddrinuse) return error.address_in_use;
    if (e == posix.eaddrnotavail) return error.address_not_available;
    if (e == posix.enetunreach or e == posix.ehostunreach) return error.network_unreachable;
    if (e == posix.etimedout) return error.timed_out;
    if (e == posix.emfile or e == posix.enfile or e == posix.enobufs or e == posix.enomem)
        return error.system_resources;
    return error.net_failed;
}

// 组播的选项号，IPv4 的（IPPROTO_IP 底下）、IPv6 的（IPPROTO_IPV6 底下）各一套：从哪块网卡发、走几跳、自己收不收得到、加入、离开
pub const cast4: [5]i32 = if (posix.darwin) .{ 9, 10, 11, 12, 13 } else .{ 32, 33, 34, 35, 36 };
pub const cast6: [5]i32 = if (posix.darwin) .{ 9, 10, 11, 12, 13 } else .{ 17, 18, 19, 20, 21 };
/// 让发广播的选项：在哪一层、第几个
pub const broadcast_opt: [2]i32 = .{ posix.sol_socket, posix.so_broadcast };

// 绑端口以前：几个程序共用这个端口（组播的，每个都收得到）
pub fn sock_share_port(s: Socket) void {
    var one: i32 = 1;
    _ = sock_setsockopt(s, posix.sol_socket, if (posix.darwin) posix.so_reuseport else posix.so_reuseaddr, &one, 4);
}

// 加入组播组的时候：只收自己加入了的。Linux 默认连这台机器上别人加入的也给（绑所有地址的那种套接字），离开了跟没离开一样
pub fn sock_only_joined(s: Socket, v6: bool) void {
    if (builtin.os != .linux) return;
    var off: i32 = 0;
    _ = sock_setsockopt(s, if (v6) 41 else 0, if (v6) 29 else 49, &off, 4); // IPV6_MULTICAST_ALL、IP_MULTICAST_ALL
}

pub fn sock_udp_setup(s: Socket) void {
    _ = s;
}

// 监听前：SO_REUSEADDR（刚关的端口能马上再绑；常量按系统，macOS 上以前按 Linux 的数设、悄悄没设上）
pub fn sock_listen_setup(s: Socket) void {
    var one: i32 = 1;
    _ = sock_setsockopt(s, posix.sol_socket, posix.so_reuseaddr, &one, 4);
}

// getaddrinfo：一个地址只给一次（SOCK_STREAM）；EAI_NONAME / EAI_NODATA 在 BSD 上是正数
pub fn sock_lookup(a: mem.Allocator, name: *const [256]u8, port: u16, out: *RawList(Address)) !void {
    var hints = #zero(PosixAddrInfo);
    hints.socktype = 1;
    var res: ?*PosixAddrInfo = null;
    const r = posix_getaddrinfo(name, null, &hints, &res);
    const not_found = if (posix.darwin) (r == 8 or r == 7) else (r == -2 or r == -5);
    if (r != 0) return if (not_found) error.address_not_available else error.net_failed;
    var p = res;
    while (p) |ai| {
        if (from_sockaddr(ai.addr, port)) |addr| out.push(a, addr);
        p = ai.next;
    }
    posix_freeaddrinfo(res);
}

// struct addrinfo：
// macOS（BSD）的 canonname 在 addr 前面（同 Windows），Linux 的在后面
const PosixAddrInfo = if (posix.darwin) BsdAddrInfo else LinuxAddrInfo;
const LinuxAddrInfo = struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: u32,
    addr: ?*const [28]u8,
    canonname: ?[*]u8,
    next: ?*LinuxAddrInfo
};
const BsdAddrInfo = struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: u32,
    canonname: ?[*]u8,
    addr: ?*const [28]u8,
    next: ?*BsdAddrInfo
};

// libc
@link_name("socket") extern fn posix_socket(af: i32, kind: i32, proto: i32) i32;
@link_name("bind") extern fn posix_bind(fd: i32, addr: *const anyopaque, len: u32) i32;
@link_name("listen") extern fn posix_listen(fd: i32, backlog: i32) i32;
@link_name("connect") extern fn posix_connect(fd: i32, addr: *const anyopaque, len: u32) i32;
@link_name("recv") extern fn posix_recv(fd: i32, buf: [*]u8, len: usize, flags: i32) isize;
@link_name("send") extern fn posix_send(fd: i32, buf: [*]const u8, len: usize, flags: i32) isize;
@link_name("setsockopt") extern fn posix_setsockopt(
    fd: i32, level: i32, name: i32, val: *const anyopaque, len: u32
) i32;
@link_name("shutdown") extern fn posix_shutdown(s: i32, how: i32) i32;
@link_name("getsockname") extern fn posix_getsockname(fd: i32, addr: *[28]u8, len: *u32) i32;
@link_name("getpeername") extern fn posix_getpeername(fd: i32, addr: *[28]u8, len: *u32) i32;
@link_name("sendto") extern fn posix_sendto(
    fd: i32, buf: [*]const u8, len: usize, flags: i32, to: *const [28]u8, tolen: u32
) isize;
@link_name("recvfrom") extern fn posix_recvfrom(
    fd: i32, buf: [*]u8, len: usize, flags: i32, from: *[28]u8, fromlen: *u32
) isize;
@link_name("getaddrinfo") extern fn posix_getaddrinfo(
    node: *const [256]u8, service: ?[*:0]const u8, hints: *const PosixAddrInfo, res: *?*PosixAddrInfo
) i32;
@link_name("freeaddrinfo") extern fn posix_freeaddrinfo(res: ?*PosixAddrInfo) void;
@link_name("close") extern fn posix_close(fd: i32) i32;
