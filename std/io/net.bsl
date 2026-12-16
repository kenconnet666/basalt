//*
网络（std.md 第 3.3 节）：TCP 的监听、接受、连接、收发和地址。等 IO 的经 Io：阻塞版直接调系统，事件版交给 IOCP / io_uring。

    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));   // 端口给 0：系统挑一个，l.port() 拿到
    // 用完后调用 l.close(fs)，提前返回也要释放。
    const c = try l.accept(fs);
    // 用完后调用 c.close(fs)，提前返回也要释放。
    const n = try c.read(fs, &buf);                                      // 0：对方关了
    try c.write_all(fs, buf[0..n]);

边界：TCP_NODELAY 默认开；Linux 写给已经关了的对方不发 SIGPIPE（MSG_NOSIGNAL），返回 error.connection_reset；监听的套接字
开 SO_REUSEADDR（Linux；Windows 的这个选项意思不一样，不开）；Windows 第一次用时 WSAStartup（不 WSACleanup，进程结束时收）。
DNS：io.lookup(io, a, "example.com", 443) 在另一个线程上调 getaddrinfo（io.run_blocking，事件版不卡循环）。
UDP：io.UdpSocket.bind / send_to / recv_from（事件版 Windows 是 WSASendTo / WSARecvFrom，Linux 是 io_uring 的 SENDMSG / RECVMSG）。
本地的流套接字：io.LocalListener / LocalStream（两个平台都是 AF_UNIX，按路径）。
还没做：IPv4 / IPv6 双栈监听、shutdown、组播和广播。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.co;
import std.core.collections.{List};

pub const NetError = error{ connection_refused, connection_reset, address_in_use, address_not_available, network_unreachable, timed_out, system_resources, net_failed, canceled };

// IPv4 / IPv6 地址 + 端口（不查 DNS）
pub const Address = struct {
    v6: bool,
    ip: [16]u8, // IPv4 用前 4 个
    port: u16,

    pub fn ip4(a: u8, b: u8, c: u8, d: u8, port: u16) Address {
        var ip = #zero([16]u8);
        ip[0] = a;
        ip[1] = b;
        ip[2] = c;
        ip[3] = d;
        return .{ .v6 = false, .ip, .port };
    }

    pub fn localhost(port: u16) Address {
        return ip4(127, 0, 0, 1, port);
    }

    // "1.2.3.4:80"、"[::1]:80"（IPv6 写在方括号里、:: 能省）；写错是 null
    pub fn parse(s: []const u8) ?Address {
        if (s.len > 0 and s[0] == '[') {
            var close: usize = 1;
            while (close < s.len and s[close] != ']') close += 1;
            if (close >= s.len or close + 1 >= s.len or s[close + 1] != ':') return null;
            const port = parse_port(s[close + 2 ..]) orelse return null;
            var a = Address{ .v6 = true, .ip = #zero([16]u8), .port };
            if (!parse_ip6(s[1..close], &a.ip)) return null;
            return a;
        }
        var colon = s.len;
        while (colon > 0) {
            colon -= 1;
            if (s[colon] == ':') break;
        }
        if (colon == 0 or s[colon] != ':') return null;
        const port = parse_port(s[colon + 1 ..]) orelse return null;
        var a = Address{ .v6 = false, .ip = #zero([16]u8), .port };
        var part: usize = 0;
        var value: u32 = 0;
        var digits: u32 = 0;
        for c in s[0..colon] {
            if (c == '.') {
                if (digits == 0 or part >= 3) return null;
                a.ip[part] = value as u8;
                part += 1;
                value = 0;
                digits = 0;
            } else if (c >= '0' and c <= '9') {
                value = value * 10 + (c - '0');
                digits += 1;
                if (value > 255 or digits > 3) return null;
            } else {
                return null;
            }
        }
        if (part != 3 or digits == 0) return null;
        a.ip[3] = value as u8;
        return a;
    }
};

fn parse_port(s: []const u8) ?u16 {
    if (s.len == 0 or s.len > 5) return null;
    var v: u32 = 0;
    for c in s {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    if (v > 65535) return null;
    return v as u16;
}

// "::1"、"fe80::1:2"、"1:2:3:4:5:6:7:8"：八组 16 位，:: 补 0
fn parse_ip6(s: []const u8, out: *[16]u8) bool {
    var groups: [8]u16 = #zero([8]u16);
    var n: usize = 0;
    var gap: ?usize = null; // :: 在第几组前面
    var i: usize = 0;
    if (s.len >= 2 and s[0] == ':' and s[1] == ':') {
        gap = 0;
        i = 2;
    }
    while (i < s.len) {
        var v: u32 = 0;
        var digits: u32 = 0;
        while (i < s.len and s[i] != ':') {
            const d = (ascii.hex_value(s[i]) orelse return false) as u32;
            v = v * 16 + d;
            digits += 1;
            if (digits > 4) return false;
            i += 1;
        }
        if (digits == 0 or n >= 8) return false;
        groups[n] = v as u16;
        n += 1;
        if (i < s.len) { // ':'
            i += 1;
            if (i < s.len and s[i] == ':') {
                if (gap != null) return false;
                gap = n;
                i += 1;
            } else if (i == s.len) {
                return false;
            }
        }
    }
    var full: [8]u16 = #zero([8]u16);
    if (gap) |g| {
        if (n >= 8) return false;
        for k in [0..g) { full[k] = groups[k]; }
        const tail = n - g;
        for k in [0..tail) { full[8 - tail + k] = groups[g + k]; }
    } else {
        if (n != 8) return false;
        full = groups;
    }
    for k in [0..8) {
        out[k * 2] = (full[k] >> 8) as u8;
        out[k * 2 + 1] = (full[k] & 0xFF) as u8;
    }
    return true;
}

//*
套接字：Windows 的 SOCKET、Linux 的 fd
查主机名（DNS、hosts 文件）得到它的地址：按系统排好的顺序，端口都填 port；从 a 分配（用完 mem.free）。
在另一个线程上查（getaddrinfo 是阻塞的）；查不到是 error.address_not_available
*//
pub fn lookup(io: Io, a: mem.Allocator, host: []const u8, port: u16) NetError![]Address {
    return run_blocking(io, lookup_sync, .{ a, host, port });
}

// 同 lookup，在调用的线程上查
pub fn lookup_sync(a: mem.Allocator, host: []const u8, port: u16) NetError![]Address {
    if (host.len == 0 or host.len >= 256) return error.address_not_available;
    var name: [256]u8 = undefined;
    for c, i in host, [0..) {
        if (c == 0) return error.address_not_available;
        name[i] = c;
    }
    name[host.len] = 0;
    var out: List(Address) = .{};
    sock_lookup(a, &name, port, &out) catch |err| { out.deinit(a); return err; }; // 按系统：sock.windows.bsl / sock.posix.bsl（getaddrinfo）
    if (out.items.len == 0) { out.deinit(a); return error.address_not_available; };
    const outcome: NetError![]Address = out.to_owned_slice(a) catch { out.deinit(a); return error.system_resources; };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// sockaddr_in / sockaddr_in6 → Address，端口换成 port（别的地址族是 null）
pub fn from_sockaddr(sa: ?*const [28]u8, port: u16) ?Address {
    const b = sa orelse return null;
    var addr = sockaddr_address(b) orelse return null;
    addr.port = port;
    return addr;
}

// sockaddr_in / sockaddr_in6 的字节 → Address（带它的端口；别的地址族是 null）
pub fn sockaddr_address(b: *const [28]u8) ?Address {
    const family = sock_family(b); // BSD：第一个字节是长度
    const port = mem.read(u16, b[2..].ptr, .big);
    var ip = #zero([16]u8);
    if (family == 2) {
        for k in [0..4) { ip[k] = b[4 + k]; }
        return Address{ .v6 = false, .ip, .port };
    }
    if (family == (ip_family(true) as u16)) {
        for k in [0..16) { ip[k] = b[8 + k]; }
        return Address{ .v6 = true, .ip, .port };
    }
    return null;
}

pub const Socket = struct { handle: i64 };

pub const TcpListener = struct {
    sock: Socket,

    // 在 addr 上监听（端口给 0 时系统挑一个）
    pub fn listen(io: Io, addr: Address) NetError!TcpListener {
        return .{ .sock = io.tcp_listen(addr) catch |err| return err };
    }

    // 等一个连进来的
    pub fn accept(self: TcpListener, io: Io) NetError!TcpStream {
        return .{ .sock = io.tcp_accept(self.sock) catch |err| return err };
    }

    // 能 await 的 accept（任务里用）
    pub fn accept_op(self: TcpListener, io: Io) Pending(NetError!TcpStream) {
        return pending(io, NetError!TcpStream, .{ .accept = self.sock });
    }

    // 实际监听的端口
    pub fn port(self: TcpListener) NetError!u16 {
        return local_port(self.sock);
    }

    pub fn close(self: TcpListener, io: Io) void {
        io.close_socket(self.sock);
    }
};

//*
本地的流套接字（同一台机器上的进程之间）：按路径监听、连接，读写同 TCP。两个平台都是 AF_UNIX
（Windows 10 1803 起有；自己定的：不用 Windows 的命名管道，两边一套接口、事件版跟 TCP 走同样的收发）。
路径最多 107 个字节；套接字文件已经有了是 error.address_in_use（上次没关就退出的，先删掉），close 时删掉它
*//
pub const LocalListener = struct {
    sock: Socket,
    path: [108]u8,
    path_len: usize,

    pub fn listen(io: Io, path: []const u8) NetError!LocalListener {
        var l = LocalListener{ .sock = undefined, .path = #zero([108]u8), .path_len = path.len };
        if (path.len == 0 or path.len >= 108) return error.address_not_available;
        for c, i in path, [0..) { l.path[i] = c; }
        l.sock = io.local_listen(path) catch |err| return err;
        return l;
    }

    pub fn accept(self: LocalListener, io: Io) NetError!LocalStream {
        return .{ .sock = io.local_accept(self.sock) catch |err| return err };
    }

    pub fn accept_op(self: LocalListener, io: Io) Pending(NetError!LocalStream) {
        return pending(io, NetError!LocalStream, .{ .local_accept = self.sock });
    }

    // 关掉、删掉套接字文件
    pub fn close(self: LocalListener, io: Io) void {
        io.close_socket(self.sock);
        delete_path(self.path[0..self.path_len]) catch {};
    }
};

pub const LocalStream = struct {
    sock: Socket,

    pub fn connect(io: Io, path: []const u8) NetError!LocalStream {
        return .{ .sock = io.local_connect(path) catch |err| return err };
    }

    // 收进 buf，返回收了几个；0 是对方关了
    pub fn read(self: LocalStream, io: Io, buf: []u8) NetError!usize {
        return io.sock_recv(self.sock, buf);
    }

    pub fn write(self: LocalStream, io: Io, data: []const u8) NetError!usize {
        return io.sock_send(self.sock, data);
    }

    pub fn write_all(self: LocalStream, io: Io, data: []const u8) NetError!void {
        var done: usize = 0;
        while (done < data.len) done += (io.sock_send(self.sock, data[done..]) catch |err| return err);
    }

    // 能 await 的写法（任务里用）
    pub fn connect_op(io: Io, path: []const u8) Pending(NetError!LocalStream) {
        return pending(io, NetError!LocalStream, .{ .local_connect = path });
    }

    pub fn read_op(self: LocalStream, io: Io, buf: []u8) Pending(NetError!usize) {
        return pending(io, NetError!usize, .{ .recv = .{ .s = self.sock, .buf } });
    }

    pub fn write_op(self: LocalStream, io: Io, data: []const u8) Pending(NetError!usize) {
        return pending(io, NetError!usize, .{ .send = .{ .s = self.sock, .data } });
    }

    pub async fn write_all_op(self: LocalStream, io: Io, data: []const u8) co.Task(NetError!void) {
        var done: usize = 0;
        while (done < data.len) done += (await self.write_op(io, data[done..]) catch |err| return err);
    }

    pub fn close(self: LocalStream, io: Io) void {
        io.close_socket(self.sock);
    }
};

// sockaddr_un：AF_UNIX（两个平台都是 1）+ 以 0 结尾的路径
pub const UnixAddr = struct { bytes: [110]u8, len: i32 };

pub fn unix_sockaddr(path: []const u8) NetError!UnixAddr {
    if (path.len == 0 or path.len >= sun_path_max) return error.address_not_available;
    var u = UnixAddr{ .bytes = #zero([110]u8), .len = (path.len as i32) + 3 };
    sock_set_family(u.bytes[0..], 1, u.len as u8); // AF_UNIX
    for c, i in path, [0..) {
        if (c == 0) return error.address_not_available;
        u.bytes[2 + i] = c;
    }
    return u;
}

// 建 AF_UNIX 的流套接字
pub fn new_local_socket() NetError!Socket {
    return new_socket_af(1, sock_stream, 0); // AF_UNIX
}

pub fn local_listen_sync(path: []const u8) NetError!Socket {
    var u = unix_sockaddr(path) catch |err| return err;
    const s = new_local_socket() catch |err| return err;
    if (sock_bind(s, &u.bytes, u.len) != 0) { const outcome: NetError!Socket = last_error(); if (outcome) |_| {} else |_| { close_sock(s); } return outcome; };
    if (sock_listen(s, 128) != 0) { const outcome: NetError!Socket = last_error(); if (outcome) |_| {} else |_| { close_sock(s); } return outcome; };
    const outcome: NetError!Socket = s;
    if (outcome) |_| {} else |_| { close_sock(s); }
    return outcome;
}

pub fn local_accept_sync(l: Socket) NetError!Socket {
    while (true) {
        const fd = sock_accept(l);
        if (fd >= 0) return Socket{ .handle = fd };
        if (!sock_interrupted()) return last_error();
    }
}

pub fn local_connect_sync(path: []const u8) NetError!Socket {
    var u = unix_sockaddr(path) catch |err| return err;
    const s = new_local_socket() catch |err| return err;
    while (true) {
        if (sock_connect(s, &u.bytes, u.len) == 0) { const outcome: NetError!Socket = s; if (outcome) |_| {} else |_| { close_sock(s); } return outcome; };
        if (!sock_interrupted()) { const outcome: NetError!Socket = last_error(); if (outcome) |_| {} else |_| { close_sock(s); } return outcome; }; // EINTR（只有 POSIX 会）：再来
    }
}

// 收到的一个数据报：长度（缓冲小了时是缓冲的长度，多出来的丢掉）和发来的地址
pub const Datagram = struct { len: usize, from: Address };

// UDP：绑一个地址（端口给 0 让系统挑），send_to / recv_from 一次一个数据报。
// Windows 上关掉了“发给没开的端口以后下一次收报 WSAECONNRESET”（SIO_UDP_CONNRESET），和 Linux 一样不报
pub const UdpSocket = struct {
    sock: Socket,

    pub fn bind(io: Io, addr: Address) NetError!UdpSocket {
        return .{ .sock = io.udp_bind(addr) catch |err| return err };
    }

    // 发一个数据报给 to，返回发了几个字节
    pub fn send_to(self: UdpSocket, io: Io, data: []const u8, to: Address) NetError!usize {
        return io.udp_send_to(self.sock, data, to);
    }

    // 收一个数据报
    pub fn recv_from(self: UdpSocket, io: Io, buf: []u8) NetError!Datagram {
        return io.udp_recv_from(self.sock, buf);
    }

    // 能 await 的写法（任务里用）
    pub fn send_to_op(self: UdpSocket, io: Io, data: []const u8, to: Address) Pending(NetError!usize) {
        return pending(io, NetError!usize, .{ .send_to = .{ .s = self.sock, .data, .to } });
    }

    pub fn recv_from_op(self: UdpSocket, io: Io, buf: []u8) Pending(NetError!Datagram) {
        return pending(io, NetError!Datagram, .{ .recv_from = .{ .s = self.sock, .buf } });
    }

    // 实际绑的端口
    pub fn port(self: UdpSocket) NetError!u16 {
        return local_port(self.sock);
    }

    pub fn close(self: UdpSocket, io: Io) void {
        io.close_socket(self.sock);
    }
};

pub const TcpStream = struct {
    sock: Socket,

    pub fn connect(io: Io, addr: Address) NetError!TcpStream {
        return .{ .sock = io.tcp_connect(addr) catch |err| return err };
    }

    // 收进 buf，返回收了几个；0 是对方关了
    pub fn read(self: TcpStream, io: Io, buf: []u8) NetError!usize {
        return io.sock_recv(self.sock, buf);
    }

    // 发一些，返回发了几个
    pub fn write(self: TcpStream, io: Io, data: []const u8) NetError!usize {
        return io.sock_send(self.sock, data);
    }

    pub fn write_all(self: TcpStream, io: Io, data: []const u8) NetError!void {
        var done: usize = 0;
        while (done < data.len) done += (io.sock_send(self.sock, data[done..]) catch |err| return err);
    }

    // 能 await 的写法（任务里用：const n = try await s.read_op(io, &buf)）
    pub fn connect_op(io: Io, addr: Address) Pending(NetError!TcpStream) {
        return pending(io, NetError!TcpStream, .{ .connect = addr });
    }

    pub fn read_op(self: TcpStream, io: Io, buf: []u8) Pending(NetError!usize) {
        return pending(io, NetError!usize, .{ .recv = .{ .s = self.sock, .buf } });
    }

    pub fn write_op(self: TcpStream, io: Io, data: []const u8) Pending(NetError!usize) {
        return pending(io, NetError!usize, .{ .send = .{ .s = self.sock, .data } });
    }

    pub async fn write_all_op(self: TcpStream, io: Io, data: []const u8) co.Task(NetError!void) {
        var done: usize = 0;
        while (done < data.len) done += (await self.write_op(io, data[done..]) catch |err| return err);
    }

    pub fn close(self: TcpStream, io: Io) void {
        io.close_socket(self.sock);
    }
};

//*
套接字当 io.Reader / io.Writer 用（协议的包只收这两个接口，std.md 第 6 节）：TcpStream、LocalStream 这样有
read(io, buf) / write_all(io, data) 的都行。网络的错误变成 read_failed / write_failed，原来的在 failure 里。

    var conn = io.stream(s, fs);
    var srv = http.Server.init(a, conn.reader(), conn.writer());
*//
pub const Stream(S: type) = struct {
    s: S,
    io: Io,
    failure: ?NetError = null,

    pub fn read(self: *Self, buf: []u8) Error!usize {
        return self.s.read(self.io, buf) catch |e| {
            self.failure = e;
            return error.read_failed;
        };
    }

    pub fn write(self: *Self, data: []const u8) Error!void {
        self.s.write_all(self.io, data) catch |e| {
            self.failure = e;
            return error.write_failed;
        };
    }

    pub fn reader(self: *Self) Reader {
        return self as Reader;
    }

    pub fn writer(self: *Self) Writer {
        return self as Writer;
    }
};

pub fn stream(s: $S, io: Io) Stream(S) {
    return .{ .s = s, .io = io };
}

// ---------------------------------------------------------------- 两个版本共用的同步实现（事件版建套接字、绑地址也用它们）
// 套接字的系统调用在 sock.windows.bsl（Winsock）/ sock.posix.bsl（BSD 套接字）：sock_ 开头的，build.md 第 1 节的按目标挑实现；
// 这里按它们写一遍（被信号打断的重来只在 POSIX 上发生：sock_interrupted 在 Windows 上总是 false）

// sockaddr_in / sockaddr_in6 的字节（端口按网络字节序）：Windows、Linux 开头是本机字节序的 u16 地址族；
// macOS（BSD）开头是一字节的长度（sin_len）、一字节的地址族（2026-12-13 修的：以前照 Linux 填，macOS 上绑、连、查端口都不对）
pub const SockAddr = struct { bytes: [28]u8, len: i32 };

pub fn to_sockaddr(a: Address) SockAddr {
    var s = SockAddr{ .bytes = #zero([28]u8), .len = if (a.v6) 28 else 16 };
    sock_set_family(s.bytes[0..], ip_family(a.v6) as u16, s.len as u8);
    s.bytes[2] = (a.port >> 8) as u8;
    s.bytes[3] = (a.port & 0xFF) as u8;
    if (a.v6) {
        for k in [0..16) { s.bytes[8 + k] = a.ip[k]; }
    } else {
        for k in [0..4) { s.bytes[4 + k] = a.ip[k]; }
    }
    return s;
}

// 新的 TCP 套接字（Windows 的 socket() 给的本来就能 overlapped）
pub fn new_socket(v6: bool) NetError!Socket {
    return new_socket_af(ip_family(v6), sock_stream, 6); // IPPROTO_TCP
}

fn ip_family(v6: bool) i32 {
    return if (!v6) 2 else af_inet6; // AF_INET / AF_INET6（三个系统各是各的）
}

// 新的套接字：af 是地址族（AF_INET / AF_INET6 / AF_UNIX）、kind 是 SOCK_STREAM / SOCK_DGRAM、proto 是 IPPROTO_TCP / UDP / 0
// （强制内联：只是调一下系统；几个调用方都不内联的话第一遍 O2 留着它、第二遍才内联掉，o2-again 报）
@inline(.always)
pub fn new_socket_af(af: i32, kind: i32, proto: i32) NetError!Socket {
    return sock_open(af, kind, proto);
}

// 建 UDP 套接字、绑地址
pub fn udp_bind_sync(addr: Address) NetError!Socket {
    const s = new_socket_af(ip_family(addr.v6), sock_dgram, 17) catch |err| return err; // IPPROTO_UDP
    bind_sock(s, addr) catch |err| { close_sock(s); return err; };
    sock_udp_setup(s); // Windows：关掉 SIO_UDP_CONNRESET
    const outcome: NetError!Socket = s;
    if (outcome) |_| {} else |_| { close_sock(s); }
    return outcome;
}

pub fn send_to_sync(s: Socket, data: []const u8, to: Address) NetError!usize {
    var sa = to_sockaddr(to);
    const n = #min(data.len, 0x40000000);
    while (true) {
        const r = sock_sendto(s, data.ptr, n, &sa.bytes, sa.len);
        if (r >= 0) return r as usize;
        if (!sock_interrupted()) return last_error();
    }
}

pub fn recv_from_sync(s: Socket, buf: []u8) NetError!Datagram {
    var sa = #zero([28]u8);
    const n = #min(buf.len, 0x40000000);
    while (true) {
        const r = sock_recvfrom(s, buf.ptr, n, &sa); // 缓冲小了时是缓冲的长度（多出来的丢掉）
        if (r >= 0) return Datagram{ .len = r as usize, .from = sockaddr_address(&sa) orelse Address.ip4(0, 0, 0, 0, 0) };
        if (!sock_interrupted()) return last_error();
    }
}

// 绑地址（ConnectEx 前要先绑一个任意地址、端口 0）
pub fn bind_sock(s: Socket, addr: Address) NetError!void {
    var sa = to_sockaddr(addr);
    if (sock_bind(s, &sa.bytes, sa.len) != 0) return last_error();
}

pub fn set_nodelay(s: Socket) void {
    var one: i32 = 1;
    _ = sock_setsockopt(s, 6, 1, &one, 4); // IPPROTO_TCP、TCP_NODELAY
}

pub fn tcp_listen_sync(addr: Address) NetError!Socket {
    const s = new_socket(addr.v6) catch |err| return err;
    sock_listen_setup(s); // POSIX：SO_REUSEADDR
    var sa = to_sockaddr(addr);
    if (sock_bind(s, &sa.bytes, sa.len) != 0) { const outcome: NetError!Socket = last_error(); if (outcome) |_| {} else |_| { close_sock(s); } return outcome; };
    if (sock_listen(s, 128) != 0) { const outcome: NetError!Socket = last_error(); if (outcome) |_| {} else |_| { close_sock(s); } return outcome; };
    const outcome: NetError!Socket = s;
    if (outcome) |_| {} else |_| { close_sock(s); }
    return outcome;
}

pub fn tcp_accept_sync(l: Socket) NetError!Socket {
    while (true) {
        const fd = sock_accept(l);
        if (fd >= 0) {
            const r = Socket{ .handle = fd };
            set_nodelay(r);
            return r;
        }
        if (!sock_interrupted()) return last_error(); // EINTR：重试
    }
}

pub fn tcp_connect_sync(addr: Address) NetError!Socket {
    const s = new_socket(addr.v6) catch |err| return err;
    var sa = to_sockaddr(addr);
    while (sock_connect(s, &sa.bytes, sa.len) != 0) {
        if (!sock_interrupted()) { const outcome: NetError!Socket = last_error(); if (outcome) |_| {} else |_| { close_sock(s); } return outcome; };
    }
    set_nodelay(s);
    const outcome: NetError!Socket = s;
    if (outcome) |_| {} else |_| { close_sock(s); }
    return outcome;
}

pub fn recv_sync(s: Socket, buf: []u8) NetError!usize {
    const n = #min(buf.len, 0x40000000);
    while (true) {
        const r = sock_recv(s, buf.ptr, n);
        if (r >= 0) return r as usize;
        if (!sock_interrupted()) return last_error();
    }
}

pub fn send_sync(s: Socket, data: []const u8) NetError!usize {
    const n = #min(data.len, 0x40000000);
    while (true) {
        const r = sock_send(s, data.ptr, n);
        if (r >= 0) return r as usize;
        if (!sock_interrupted()) return last_error();
    }
}

pub fn close_sock(s: Socket) void {
    sock_close(s);
}

// 套接字绑的本地端口（getsockname）
pub fn local_port(s: Socket) NetError!u16 {
    var b = #zero([28]u8);
    if (sock_getsockname(s, &b) != 0) return last_error();
    return mem.read(u16, b[2..].ptr, .big);
}

// 系统的错误号 → NetError（Windows 是 WSA 的错误号，Linux 是 errno）
pub fn net_error_code(e: i32) NetError {
    return sock_error_code(e);
}

fn last_error() NetError {
    return sock_error_code(sock_error());
}
