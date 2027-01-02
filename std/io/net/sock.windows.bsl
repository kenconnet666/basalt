// 套接字的系统调用（net.bsl 用）：Windows 的 Winsock（别的系统的在 sock.posix.bsl）

import std.core.mem;
import std.core.collections.{RawList};
import ..win32.{place_gone};

pub const sock_stream: i32 = 1;
pub const sock_dgram: i32 = 2;
pub const af_inet6: i32 = 23;
pub const sun_path_max: usize = 108; // sockaddr_un 的 sun_path

// sockaddr 开头的地址族：本机字节序的 u16（len 是整个 sockaddr 的长度，BSD 才用）
pub fn sock_set_family(b: []u8, family: u16, len: u8) void {
    _ = len;
    mem.write(u16, b.ptr, family, mem.native);
}

pub fn sock_family(b: *const [28]u8) u16 {
    return mem.read(u16, b, mem.native);
}

// socket() 给的本来就能 overlapped
pub fn sock_open(af: i32, kind: i32, proto: i32) !Socket {
    wsa_init();
    const s = win_socket(af, kind, proto);
    if (s == 0xFFFFFFFFFFFFFFFF) return sock_error_code(WSAGetLastError()); // INVALID_SOCKET
    return Socket{ .handle = s as i64 };
}

pub fn sock_close(s: Socket) void {
    place_gone(s.handle);
    _ = closesocket(s.handle as u64);
}

pub fn sock_bind(s: Socket, sa: *const anyopaque, len: i32) i32 {
    return win_bind(s.handle as u64, sa, len);
}

pub fn sock_listen(s: Socket, backlog: i32) i32 {
    return win_listen(s.handle as u64, -backlog); // SOMAXCONN_HINT：写正数最多当 200，负的才照这个数（200～65535）
}

pub fn sock_connect(s: Socket, sa: *const anyopaque, len: i32) i32 {
    return win_connect(s.handle as u64, sa, len);
}

// 收、发、连不等着（没有就 sock_would_block）；限时地连、发用，用完换回来
pub fn sock_set_nonblock(s: Socket, on: bool) void {
    var v: u32 = if (on) 1 else 0;
    _ = win_ioctlsocket(s.handle as u64, #bit_cast(i32, 0x8004667E as u32), &v); // FIONBIO
}

pub fn sock_finish_writing(s: Socket) void {
    _ = win_shutdown(s.handle as u64, 1); // SD_SEND
}

pub fn sock_abort(s: Socket) void {
    _ = win_shutdown(s.handle as u64, 2); // SD_BOTH：往后的不行了，已经在等的它叫不醒
    _ = CancelIoEx(#ptr_from_int(*anyopaque, s.handle as usize), null);
}

// 不等的那次没有马上做完：WSAEWOULDBLOCK
pub fn sock_would_block() bool {
    return WSAGetLastError() == 10035;
}

// 收发没成是因为套接字设成了不等的
pub fn sock_not_ready(s: Socket) bool {
    _ = s;
    return sock_would_block();
}

// 攒着的错（connect 有了结果时：0 是连上了）
pub fn sock_held_error(s: Socket) i32 {
    var e: i32 = 0;
    var len: i32 = 4;
    return if (win_getsockopt(s.handle as u64, 0xFFFF, 0x1007, &e, &len) == 0) e else WSAGetLastError(); // SO_ERROR
}

// 连进来的套接字；出错是 -1
pub fn sock_accept(s: Socket) i64 {
    const r = win_accept(s.handle as u64, null, null);
    return if (r == 0xFFFFFFFFFFFFFFFF) -1 else r as i64;
}

pub fn sock_recv(s: Socket, buf: [*]u8, n: usize) isize {
    return win_recv(s.handle as u64, buf, n as i32, 0) as isize;
}

pub fn sock_send(s: Socket, data: [*]const u8, n: usize) isize {
    return win_send(s.handle as u64, data, n as i32, 0) as isize;
}

pub fn sock_sendto(s: Socket, data: [*]const u8, n: usize, to: *const [28]u8, tolen: i32) isize {
    return win_sendto(s.handle as u64, data, n as i32, 0, to, tolen) as isize;
}

// 缓冲小了（WSAEMSGSIZE）：收到的是前面那截，当缓冲的长度
pub fn sock_recvfrom(s: Socket, buf: [*]u8, n: usize, from: *[28]u8) isize {
    var len: i32 = 28;
    const r = win_recvfrom(s.handle as u64, buf, n as i32, 0, from, &len);
    if (r < 0 and WSAGetLastError() == 10040) return n as isize;
    return r as isize;
}

pub fn sock_setsockopt(s: Socket, level: i32, name: i32, val: *const anyopaque, len: i32) i32 {
    return win_setsockopt(s.handle as u64, level, name, val, len);
}

pub fn sock_getsockname(s: Socket, b: *[28]u8) i32 {
    var len: i32 = 28;
    return win_getsockname(s.handle as u64, b, &len);
}

pub fn sock_getpeername(s: Socket, b: *[28]u8) i32 {
    var len: i32 = 28;
    return win_getpeername(s.handle as u64, b, &len);
}

pub fn sock_error() i32 {
    return WSAGetLastError();
}

// Winsock 的调用不会被信号打断
pub fn sock_interrupted() bool {
    return false;
}

// 没成是因为这头正被别的线程关着：多半错误号自己就说是关了（sock_error_code），刚进去、那头关到一半时说的是
// “没在监听、没绑”（WSAEINVAL）、“没连上”（WSAENOTCONN）——几千到几万次里有一次（2027-01-02 CI 上撞见）。
// 给 accept 的都 listen 过，给收发的都连好了、绑好了，只会是这个意思
pub fn sock_closing() bool {
    return WSAGetLastError() in .{ 10022, 10057 };
}

pub fn sock_unlistened() bool {
    return sock_closing();
}

// WSA 的错误号 → anyerror
pub fn sock_error_code(e: i32) anyerror {
    if (e == 10038 or e == 10004) return error.closed; // WSAENOTSOCK、WSAEINTR：这头关了（正等着的时候是后一个）
    if (e == 10061) return error.connection_refused; // WSAECONNREFUSED
    if (e == 10054 or e == 10053 or e == 10058) return error.connection_reset; // WSAECONNRESET / WSAECONNABORTED / WSAESHUTDOWN
    if (e == 10048) return error.address_in_use; // WSAEADDRINUSE
    if (e == 10049) return error.address_not_available; // WSAEADDRNOTAVAIL
    if (e == 10051 or e == 10065) return error.network_unreachable; // WSAENETUNREACH / WSAEHOSTUNREACH
    if (e == 10060) return error.timed_out; // WSAETIMEDOUT
    if (e == 10055 or e == 10024) return error.system_resources; // WSAENOBUFS / WSAEMFILE
    return error.net_failed;
}

// 组播的选项号，IPv4 的（IPPROTO_IP 底下）、IPv6 的（IPPROTO_IPV6 底下）各一套：从哪块网卡发、走几跳、自己收不收得到、加入、离开
pub const cast4: [5]i32 = .{ 9, 10, 11, 12, 13 };
pub const cast6: [5]i32 = .{ 9, 10, 11, 12, 13 };
/// 让发广播的选项：在哪一层、第几个
pub const broadcast_opt: [2]i32 = .{ 0xffff, 0x20 };

// 绑端口以前：几个程序共用这个端口（组播的，每个都收得到）
pub fn sock_share_port(s: Socket) void {
    var one: i32 = 1;
    _ = sock_setsockopt(s, 0xffff, 4, &one, 4); // SO_REUSEADDR：Windows 上就是几个程序共用
}

// 加入组播组的时候：只收自己加入了的。Linux 默认连这台机器上别人加入的也给（绑所有地址的那种套接字），离开了跟没离开一样
pub fn sock_only_joined(s: Socket, v6: bool) void {
    _ = .{ s, v6 };
}

// UDP：关掉“发给没开的端口以后下一次收报 WSAECONNRESET”（SIO_UDP_CONNRESET），和 Linux 一样不报
pub fn sock_udp_setup(s: Socket) void {
    var off: u32 = 0;
    var bytes: u32 = 0;
    _ = win_ioctl_u32(s.handle as u64, 0x9800000C, &off, 4, null, 0, &bytes, null, null);
}

// 监听前：Windows 不设 SO_REUSEADDR（它的意思是能抢别人的端口）
pub fn sock_listen_setup(s: Socket) void {
    _ = s;
}

// getaddrinfo：一个地址只给一次（SOCK_STREAM）
pub fn sock_lookup(a: mem.Allocator, name: *const [256]u8, port: u16, out: *RawList(Address)) !void {
    wsa_init();
    var hints = #zero(WinAddrInfo);
    hints.socktype = 1;
    var res: ?*WinAddrInfo = null;
    const r = win_getaddrinfo(name, null, &hints, &res);
    if (r != 0) return if (r == 11001 or r == 11004) error.address_not_available else error.net_failed; // WSAHOST_NOT_FOUND / WSANO_DATA
    var p = res;
    while (p) |ai| {
        if (from_sockaddr(ai.addr, port)) |addr| out.push(a, addr);
        p = ai.next;
    }
    win_freeaddrinfo(res);
}

// struct addrinfo（canonname 在 addr 前面）
const WinAddrInfo = struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: usize,
    canonname: ?[*]u8,
    addr: ?*const [28]u8,
    next: ?*WinAddrInfo
};

// Windows 第一次用 Winsock 时初始化一次（多个线程同时来时只有一个真做）
var wsa_state: u32 = 0; // 0 没做、1 在做、2 做完了

fn wsa_init() void {
    if (#atomic_load(&wsa_state, .acquire) == 2) return;
    if (#atomic_cmpxchg(&wsa_state, 0, 1, .acq_rel, .acquire) == null) {
        var data = #zero([512]u8); // WSADATA（x64 上 408 字节）
        _ = WSAStartup(0x0202, &data);
        #atomic_store(&wsa_state, 2, .release);
        return;
    }
    while (#atomic_load(&wsa_state, .acquire) != 2) #spin_hint();
}

// ws2_32
extern fn WSAStartup(version: u16, data: *[512]u8) i32;
extern fn WSAGetLastError() i32;
extern fn closesocket(s: u64) i32;
@link_name("socket") extern fn win_socket(af: i32, kind: i32, proto: i32) u64;
@link_name("bind") extern fn win_bind(s: u64, addr: *const anyopaque, len: i32) i32; // sockaddr_in / in6 / un
@link_name("listen") extern fn win_listen(s: u64, backlog: i32) i32;
@link_name("accept") extern fn win_accept(s: u64, addr: ?*[28]u8, len: ?*i32) u64;
@link_name("connect") extern fn win_connect(s: u64, addr: *const anyopaque, len: i32) i32;
@link_name("recv") extern fn win_recv(s: u64, buf: [*]u8, len: i32, flags: i32) i32;
@link_name("send") extern fn win_send(s: u64, buf: [*]const u8, len: i32, flags: i32) i32;
@link_name("setsockopt") extern fn win_setsockopt(s: u64, level: i32, name: i32, val: *const anyopaque, len: i32) i32;
@link_name("getsockopt") extern fn win_getsockopt(s: u64, level: i32, name: i32, val: *i32, len: *i32) i32;
@link_name("ioctlsocket") extern fn win_ioctlsocket(s: u64, cmd: i32, arg: *u32) i32;
extern fn CancelIoEx(h: ?*anyopaque, ov: ?*anyopaque) i32;
@link_name("shutdown") extern fn win_shutdown(s: u64, how: i32) i32;
@link_name("getsockname") extern fn win_getsockname(s: u64, addr: *[28]u8, len: *i32) i32;
@link_name("getpeername") extern fn win_getpeername(s: u64, addr: *[28]u8, len: *i32) i32;
@link_name("sendto") extern fn win_sendto(
    s: u64, buf: [*]const u8, len: i32, flags: i32, to: *const [28]u8, tolen: i32
) i32;
@link_name("recvfrom") extern fn win_recvfrom(
    s: u64, buf: [*]u8, len: i32, flags: i32, from: *[28]u8, fromlen: *i32
) i32;
@link_name("WSAIoctl") extern fn win_ioctl_u32(
    s: u64, code: u32, input: *const u32, in_len: u32, output: ?*anyopaque, out_len: u32, bytes: *u32, ov: ?*anyopaque,
    done: ?*anyopaque
) i32;
@link_name("getaddrinfo") extern fn win_getaddrinfo(
    node: *const [256]u8, service: ?[*:0]const u8, hints: *const WinAddrInfo, res: *?*WinAddrInfo
) i32;
@link_name("freeaddrinfo") extern fn win_freeaddrinfo(res: ?*WinAddrInfo) void;
