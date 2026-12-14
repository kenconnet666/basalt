//*
网络（std.md 第 3.3 节）：TCP 的监听、接受、连接、收发和地址。等 IO 的经 Io：阻塞版直接调系统，事件版交给 IOCP / io_uring。

    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));   // 端口给 0：系统挑一个，l.port() 拿到
    defer l.close(fs);
    const c = try l.accept(fs);
    defer c.close(fs);
    const n = try c.read(fs, &buf);                                      // 0：对方关了
    try c.write_all(fs, buf[0..n]);

边界：TCP_NODELAY 默认开；Linux 写给已经关了的对方不发 SIGPIPE（MSG_NOSIGNAL），返回 error.connection_reset；监听的套接字
开 SO_REUSEADDR（Linux；Windows 的这个选项意思不一样，不开）；Windows 第一次用时 WSAStartup（不 WSACleanup，进程结束时收）。
DNS：io.lookup(io, a, "example.com", 443) 在另一个线程上调 getaddrinfo（io.run_blocking，事件版不卡循环）。
UDP：io.UdpSocket.bind / send_to / recv_from（事件版 Windows 是 WSASendTo / WSARecvFrom，Linux 是 io_uring 的 SENDMSG / RECVMSG）。
本地的流套接字：io.LocalListener / LocalStream（两个平台都是 AF_UNIX，按路径）。
还没做：IPv4 / IPv6 双栈监听、shutdown、组播和广播。
*//

import builtin;
import std.core.mem;
import std.core.text.ascii;
import std.core.concurrent.co;
import std.core.collections.{List};
import std.core.posix;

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
        for (s[0..colon]) |c| {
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
    for (s) |c| {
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
        for (0..g) |k| full[k] = groups[k];
        const tail = n - g;
        for (0..tail) |k| full[8 - tail + k] = groups[g + k];
    } else {
        if (n != 8) return false;
        full = groups;
    }
    for (0..8) |k| {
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
    for (host, 0..) |c, i| {
        if (c == 0) return error.address_not_available;
        name[i] = c;
    }
    name[host.len] = 0;
    var out: List(Address) = .{};
    errdefer out.deinit(a);
    if (builtin.os == .windows) {
        wsa_init();
        var hints = #zero(WinAddrInfo);
        hints.socktype = if (builtin.os == .windows) 1 else posix.sock_stream; // SOCK_STREAM：一个地址只给一次
        var res: ?*WinAddrInfo = null;
        const r = win_getaddrinfo(&name, null, &hints, &res);
        if (r != 0) return if (r == 11001 or r == 11004) error.address_not_available else error.net_failed; // WSAHOST_NOT_FOUND / WSANO_DATA
        defer win_freeaddrinfo(res);
        var p = res;
        while (p) |ai| {
            if (from_sockaddr(ai.addr, port)) |addr| out.push(a, addr) catch return error.system_resources;
            p = ai.next;
        }
    } else {
        var hints = #zero(PosixAddrInfo);
        hints.socktype = 1;
        var res: ?*PosixAddrInfo = null;
        const r = posix_getaddrinfo(&name, null, &hints, &res);
        const not_found = if (posix.darwin) (r == 8 or r == 7) else (r == -2 or r == -5); // EAI_NONAME / EAI_NODATA（BSD 的是正数）
        if (r != 0) return if (not_found) error.address_not_available else error.net_failed;
        defer posix_freeaddrinfo(res);
        var p = res;
        while (p) |ai| {
            if (from_sockaddr(ai.addr, port)) |addr| out.push(a, addr) catch return error.system_resources;
            p = ai.next;
        }
    }
    if (out.items.len == 0) return error.address_not_available;
    return out.to_owned_slice(a) catch return error.system_resources;
}

// sockaddr_in / sockaddr_in6 → Address，端口换成 port（别的地址族是 null）
fn from_sockaddr(sa: ?*const [28]u8, port: u16) ?Address {
    const b = sa orelse return null;
    var addr = sockaddr_address(b) orelse return null;
    addr.port = port;
    return addr;
}

// sockaddr_in / sockaddr_in6 的字节 → Address（带它的端口；别的地址族是 null）
pub fn sockaddr_address(b: *const [28]u8) ?Address {
    const family = if (posix.darwin) (b[1] as u16) else mem.le((b[0] as u16) | ((b[1] as u16) << 8)); // BSD：第一个字节是长度
    const port = ((b[2] as u16) << 8) | (b[3] as u16);
    var ip = #zero([16]u8);
    if (family == 2) {
        for (0..4) |k| ip[k] = b[4 + k];
        return Address{ .v6 = false, .ip, .port };
    }
    if (family == (ip_family(true) as u16)) {
        for (0..16) |k| ip[k] = b[8 + k];
        return Address{ .v6 = true, .ip, .port };
    }
    return null;
}

// struct addrinfo：Windows 和 Linux 的 canonname / addr 顺序不一样
const WinAddrInfo = struct { flags: i32, family: i32, socktype: i32, protocol: i32, addrlen: usize, canonname: ?[*]u8, addr: ?*const [28]u8, next: ?*WinAddrInfo };
// macOS（BSD）的 canonname 在 addr 前面（同 Windows），Linux 的在后面
const PosixAddrInfo = if (posix.darwin) BsdAddrInfo else LinuxAddrInfo;
const LinuxAddrInfo = struct { flags: i32, family: i32, socktype: i32, protocol: i32, addrlen: u32, addr: ?*const [28]u8, canonname: ?[*]u8, next: ?*LinuxAddrInfo };
const BsdAddrInfo = struct { flags: i32, family: i32, socktype: i32, protocol: i32, addrlen: u32, canonname: ?[*]u8, addr: ?*const [28]u8, next: ?*BsdAddrInfo };

pub const Socket = struct { handle: i64 };

pub const TcpListener = struct {
    sock: Socket,

    // 在 addr 上监听（端口给 0 时系统挑一个）
    pub fn listen(io: Io, addr: Address) NetError!TcpListener {
        return .{ .sock = try io.tcp_listen(addr) };
    }

    // 等一个连进来的
    pub fn accept(self: TcpListener, io: Io) NetError!TcpStream {
        return .{ .sock = try io.tcp_accept(self.sock) };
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
        for (path, 0..) |c, i| l.path[i] = c;
        l.sock = try io.local_listen(path);
        return l;
    }

    pub fn accept(self: LocalListener, io: Io) NetError!LocalStream {
        return .{ .sock = try io.local_accept(self.sock) };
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
        return .{ .sock = try io.local_connect(path) };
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
        while (done < data.len) done += try io.sock_send(self.sock, data[done..]);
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
        while (done < data.len) done += try await self.write_op(io, data[done..]);
    }

    pub fn close(self: LocalStream, io: Io) void {
        io.close_socket(self.sock);
    }
};

// sockaddr_un：AF_UNIX（两个平台都是 1）+ 以 0 结尾的路径
pub const UnixAddr = struct { bytes: [110]u8, len: i32 };

pub fn unix_sockaddr(path: []const u8) NetError!UnixAddr {
    const max: usize = if (posix.darwin) 104 else 108; // sun_path 的大小
    if (path.len == 0 or path.len >= max) return error.address_not_available;
    var u = UnixAddr{ .bytes = #zero([110]u8), .len = (path.len as i32) + 3 };
    if (posix.darwin) { // BSD：sun_len、sun_family 各一字节
        u.bytes[0] = u.len as u8;
        u.bytes[1] = 1;
    } else {
        set_family(u.bytes[0..], 1); // AF_UNIX
    }
    for (path, 0..) |c, i| {
        if (c == 0) return error.address_not_available;
        u.bytes[2 + i] = c;
    }
    return u;
}

// 建 AF_UNIX 的流套接字
pub fn new_local_socket() NetError!Socket {
    return new_socket_af(1, if (builtin.os == .windows) 1 else posix.sock_stream, 0); // AF_UNIX、SOCK_STREAM
}

pub fn local_listen_sync(path: []const u8) NetError!Socket {
    var u = try unix_sockaddr(path);
    const s = try new_local_socket();
    errdefer close_sock(s);
    const r = if (builtin.os == .windows) win_bind(s.handle as u64, &u.bytes, u.len) else posix_bind(s.handle as i32, &u.bytes, u.len as u32);
    if (r != 0) return last_error();
    if (listen_any(s, 128) != 0) return last_error();
    return s;
}

pub fn local_accept_sync(l: Socket) NetError!Socket {
    while (true) {
        if (builtin.os == .windows) {
            const s = win_accept(l.handle as u64, null, null);
            if (s == 0xFFFFFFFFFFFFFFFF) return last_error();
            return Socket{ .handle = s as i64 };
        } else {
            const s = posix.accept_cloexec(l.handle as i32);
            if (s >= 0) return Socket{ .handle = s as i64 };
            if (errno_net() != 4) return last_error();
        }
    }
}

pub fn local_connect_sync(path: []const u8) NetError!Socket {
    var u = try unix_sockaddr(path);
    const s = try new_local_socket();
    errdefer close_sock(s);
    while (true) {
        const r = if (builtin.os == .windows) win_connect(s.handle as u64, &u.bytes, u.len) else posix_connect(s.handle as i32, &u.bytes, u.len as u32);
        if (r == 0) return s;
        if (builtin.os == .windows or errno_net() != 4) return last_error();
    }
}

// 收到的一个数据报：长度（缓冲小了时是缓冲的长度，多出来的丢掉）和发来的地址
pub const Datagram = struct { len: usize, from: Address };

// UDP：绑一个地址（端口给 0 让系统挑），send_to / recv_from 一次一个数据报。
// Windows 上关掉了“发给没开的端口以后下一次收报 WSAECONNRESET”（SIO_UDP_CONNRESET），和 Linux 一样不报
pub const UdpSocket = struct {
    sock: Socket,

    pub fn bind(io: Io, addr: Address) NetError!UdpSocket {
        return .{ .sock = try io.udp_bind(addr) };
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
        return .{ .sock = try io.tcp_connect(addr) };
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
        while (done < data.len) done += try io.sock_send(self.sock, data[done..]);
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
        while (done < data.len) done += try await self.write_op(io, data[done..]);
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

// sockaddr_in / sockaddr_in6 的字节（端口按网络字节序）：Windows、Linux 开头是本机字节序的 u16 地址族；
// macOS（BSD）开头是一字节的长度（sin_len）、一字节的地址族（2026-12-13 修的：以前照 Linux 填，macOS 上绑、连、查端口都不对）
pub const SockAddr = struct { bytes: [28]u8, len: i32 };

pub fn to_sockaddr(a: Address) SockAddr {
    var s = SockAddr{ .bytes = #zero([28]u8), .len = if (a.v6) 28 else 16 };
    const family = ip_family(a.v6) as u16;
    if (posix.darwin) {
        s.bytes[0] = s.len as u8;
        s.bytes[1] = family as u8;
    } else {
        set_family(s.bytes[0..], family);
    }
    s.bytes[2] = (a.port >> 8) as u8;
    s.bytes[3] = (a.port & 0xFF) as u8;
    if (a.v6) {
        for (0..16) |k| s.bytes[8 + k] = a.ip[k];
    } else {
        for (0..4) |k| s.bytes[4 + k] = a.ip[k];
    }
    return s;
}

// Windows、Linux 的 sockaddr 开头的地址族：本机字节序的 u16（大端的目标上高字节在前）
fn set_family(b: []u8, family: u16) void {
    const v = mem.le(family);
    b[0] = (v & 0xFF) as u8;
    b[1] = (v >> 8) as u8;
}

// 新的 TCP 套接字（Windows 的 socket() 给的本来就能 overlapped）
pub fn new_socket(v6: bool) NetError!Socket {
    return new_socket_af(ip_family(v6), if (builtin.os == .windows) 1 else posix.sock_stream, 6); // SOCK_STREAM、IPPROTO_TCP
}

fn ip_family(v6: bool) i32 {
    return if (!v6) 2 else if (builtin.os == .windows) 23 else if (posix.darwin) 30 else 10; // AF_INET / AF_INET6
}

// 新的套接字：af 是地址族（AF_INET / AF_INET6 / AF_UNIX）、kind 是 SOCK_STREAM / SOCK_DGRAM、proto 是 IPPROTO_TCP / UDP / 0
// （强制内联：只是调一下系统；几个调用方都不内联的话第一遍 O2 留着它、第二遍才内联掉，o2-again 报）
@inline(.always)
pub fn new_socket_af(af: i32, kind: i32, proto: i32) NetError!Socket {
    if (builtin.os == .windows) {
        wsa_init();
        const s = win_socket(af, kind, proto);
        if (s == 0xFFFFFFFFFFFFFFFF) return last_error(); // INVALID_SOCKET
        return Socket{ .handle = s as i64 };
    } else {
        const s = posix_socket(af, kind | posix.sock_cloexec, proto);
        if (s < 0) return last_error();
        posix.after_socket(s); // macOS：补 CLOEXEC、SO_NOSIGPIPE
        return Socket{ .handle = s as i64 };
    }
}

// 建 UDP 套接字、绑地址
pub fn udp_bind_sync(addr: Address) NetError!Socket {
    const s = try new_socket_af(ip_family(addr.v6), if (builtin.os == .windows) 2 else posix.sock_dgram, 17); // SOCK_DGRAM、IPPROTO_UDP
    errdefer close_sock(s);
    try bind_sock(s, addr);
    if (builtin.os == .windows) {
        var off: u32 = 0;
        var bytes: u32 = 0;
        _ = win_ioctl_u32(s.handle as u64, 0x9800000C, &off, 4, null, 0, &bytes, null, null); // SIO_UDP_CONNRESET = FALSE
    }
    return s;
}

pub fn send_to_sync(s: Socket, data: []const u8, to: Address) NetError!usize {
    var sa = to_sockaddr(to);
    const n = #min(data.len, 0x40000000);
    while (true) {
        if (builtin.os == .windows) {
            const r = win_sendto(s.handle as u64, data.ptr, n as i32, 0, &sa.bytes, sa.len);
            if (r < 0) return last_error();
            return r as usize;
        } else {
            const r = posix_sendto(s.handle as i32, data.ptr, n, 0, &sa.bytes, sa.len as u32);
            if (r >= 0) return r as usize;
            if (errno_net() != 4) return last_error();
        }
    }
}

pub fn recv_from_sync(s: Socket, buf: []u8) NetError!Datagram {
    var sa = #zero([28]u8);
    const n = #min(buf.len, 0x40000000);
    while (true) {
        if (builtin.os == .windows) {
            var len: i32 = 28;
            var r = win_recvfrom(s.handle as u64, buf.ptr, n as i32, 0, &sa, &len);
            if (r < 0) {
                const e = WSAGetLastError();
                if (e != 10040) return net_error_code(e); // WSAEMSGSIZE：缓冲小了，收到的是前面那截
                r = n as i32;
            }
            return Datagram{ .len = r as usize, .from = sockaddr_address(&sa) orelse Address.ip4(0, 0, 0, 0, 0) };
        } else {
            var len: u32 = 28;
            const r = posix_recvfrom(s.handle as i32, buf.ptr, n, 0, &sa, &len);
            if (r >= 0) return Datagram{ .len = r as usize, .from = sockaddr_address(&sa) orelse Address.ip4(0, 0, 0, 0, 0) };
            if (errno_net() != 4) return last_error();
        }
    }
}

// 绑地址（ConnectEx 前要先绑一个任意地址、端口 0）
pub fn bind_sock(s: Socket, addr: Address) NetError!void {
    var sa = to_sockaddr(addr);
    if (bind_any(s, &sa.bytes, sa.len) != 0) return last_error();
}

pub fn set_nodelay(s: Socket) void {
    var one: i32 = 1;
    _ = setsockopt_any(s, 6, 1, &one, 4); // IPPROTO_TCP、TCP_NODELAY
}

pub fn tcp_listen_sync(addr: Address) NetError!Socket {
    const s = try new_socket(addr.v6);
    errdefer close_sock(s);
    if (builtin.os != .windows) {
        var one: i32 = 1;
        _ = setsockopt_any(s, posix.sol_socket, posix.so_reuseaddr, &one, 4); // macOS 上以前按 Linux 的数设、悄悄没设上
    }
    var sa = to_sockaddr(addr);
    if (bind_any(s, &sa.bytes, sa.len) != 0) return last_error();
    if (listen_any(s, 128) != 0) return last_error();
    return s;
}

pub fn tcp_accept_sync(l: Socket) NetError!Socket {
    while (true) {
        if (builtin.os == .windows) {
            const s = win_accept(l.handle as u64, null, null);
            if (s == 0xFFFFFFFFFFFFFFFF) return last_error();
            const r = Socket{ .handle = s as i64 };
            set_nodelay(r);
            return r;
        } else {
            const s = posix.accept_cloexec(l.handle as i32);
            if (s >= 0) {
                const r = Socket{ .handle = s as i64 };
                set_nodelay(r);
                return r;
            }
            if (errno_net() != 4) return last_error(); // EINTR：重试
        }
    }
}

pub fn tcp_connect_sync(addr: Address) NetError!Socket {
    const s = try new_socket(addr.v6);
    errdefer close_sock(s);
    var sa = to_sockaddr(addr);
    while (connect_any(s, &sa.bytes, sa.len) != 0) {
        if (builtin.os == .windows or errno_net() != 4) return last_error();
    }
    set_nodelay(s);
    return s;
}

pub fn recv_sync(s: Socket, buf: []u8) NetError!usize {
    const n = #min(buf.len, 0x40000000);
    while (true) {
        if (builtin.os == .windows) {
            const r = win_recv(s.handle as u64, buf.ptr, n as i32, 0);
            if (r < 0) return last_error();
            return r as usize;
        } else {
            const r = posix_recv(s.handle as i32, buf.ptr, n, 0);
            if (r >= 0) return r as usize;
            if (errno_net() != 4) return last_error();
        }
    }
}

pub fn send_sync(s: Socket, data: []const u8) NetError!usize {
    const n = #min(data.len, 0x40000000);
    while (true) {
        if (builtin.os == .windows) {
            const r = win_send(s.handle as u64, data.ptr, n as i32, 0);
            if (r < 0) return last_error();
            return r as usize;
        } else {
            const r = posix_send(s.handle as i32, data.ptr, n, posix.msg_nosignal);
            if (r >= 0) return r as usize;
            if (errno_net() != 4) return last_error();
        }
    }
}

pub fn close_sock(s: Socket) void {
    if (builtin.os == .windows) {
        _ = closesocket(s.handle as u64);
    } else {
        _ = posix_close(s.handle as i32);
    }
}

// 套接字绑的本地端口（getsockname）
pub fn local_port(s: Socket) NetError!u16 {
    var b = #zero([28]u8);
    var len: i32 = 28;
    if (builtin.os == .windows) {
        if (win_getsockname(s.handle as u64, &b, &len) != 0) return last_error();
    } else {
        var ulen: u32 = 28;
        if (posix_getsockname(s.handle as i32, &b, &ulen) != 0) return last_error();
    }
    return ((b[2] as u16) << 8) | (b[3] as u16);
}

// 系统的错误号 → NetError（Windows 是 WSA 的错误号，Linux 是 errno）
pub fn net_error_code(e: i32) NetError {
    if (builtin.os == .windows) {
        if (e == 10061) return error.connection_refused; // WSAECONNREFUSED
        if (e == 10054 or e == 10053 or e == 10058) return error.connection_reset; // WSAECONNRESET / WSAECONNABORTED / WSAESHUTDOWN
        if (e == 10048) return error.address_in_use; // WSAEADDRINUSE
        if (e == 10049) return error.address_not_available; // WSAEADDRNOTAVAIL
        if (e == 10051 or e == 10065) return error.network_unreachable; // WSAENETUNREACH / WSAEHOSTUNREACH
        if (e == 10060) return error.timed_out; // WSAETIMEDOUT
        if (e == 10055 or e == 10024) return error.system_resources; // WSAENOBUFS / WSAEMFILE
    } else {
        if (e == posix.econnrefused) return error.connection_refused;
        if (e == posix.econnreset or e == posix.epipe or e == posix.econnaborted) return error.connection_reset;
        if (e == posix.eaddrinuse) return error.address_in_use;
        if (e == posix.eaddrnotavail) return error.address_not_available;
        if (e == posix.enetunreach or e == posix.ehostunreach) return error.network_unreachable;
        if (e == posix.etimedout) return error.timed_out;
        if (e == posix.emfile or e == posix.enfile or e == posix.enobufs or e == posix.enomem) return error.system_resources;
    }
    return error.net_failed;
}

fn last_error() NetError {
    if (builtin.os == .windows) return net_error_code(WSAGetLastError());
    return net_error_code(errno_net());
}

fn errno_net() i32 {
    if (builtin.os == .windows) {
        return 0;
    } else {
        return posix.errno();
    }
}

// 下面几个两边签名不一样的（SOCKET 是 64 位、fd 是 int）：分开声明、链接名一样。另一个平台的写在 else 里
// （编译期就知道的 if 只生成走得到的那支；写在 if 后面的还会生成，一个模块里就有两个同名的声明）
fn setsockopt_any(s: Socket, level: i32, name: i32, val: *const anyopaque, len: i32) i32 {
    if (builtin.os == .windows) {
        return win_setsockopt(s.handle as u64, level, name, val, len);
    } else {
        return posix_setsockopt(s.handle as i32, level, name, val, len as u32);
    }
}

fn bind_any(s: Socket, sa: *const [28]u8, len: i32) i32 {
    if (builtin.os == .windows) {
        return win_bind(s.handle as u64, sa, len);
    } else {
        return posix_bind(s.handle as i32, sa, len as u32);
    }
}

fn listen_any(s: Socket, backlog: i32) i32 {
    if (builtin.os == .windows) {
        return win_listen(s.handle as u64, backlog);
    } else {
        return posix_listen(s.handle as i32, backlog);
    }
}

fn connect_any(s: Socket, sa: *const [28]u8, len: i32) i32 {
    if (builtin.os == .windows) {
        return win_connect(s.handle as u64, sa, len);
    } else {
        return posix_connect(s.handle as i32, sa, len as u32);
    }
}

// Windows 第一次用 Winsock 时初始化一次（多个线程同时来时只有一个真做）
var wsa_state: u32 = 0; // 0 没做、1 在做、2 做完了

pub fn wsa_init() void {
    if (#atomic_load(&wsa_state, .acquire) == 2) return;
    if (#atomic_cmpxchg(&wsa_state, 0, 1, .acq_rel, .acquire) == null) {
        var data = #zero([512]u8); // WSADATA（x64 上 408 字节）
        _ = WSAStartup(0x0202, &data);
        #atomic_store(&wsa_state, 2, .release);
        return;
    }
    while (#atomic_load(&wsa_state, .acquire) != 2) #spin_hint();
}

// Windows（ws2_32）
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
@link_name("getsockname") extern fn win_getsockname(s: u64, addr: *[28]u8, len: *i32) i32;
@link_name("sendto") extern fn win_sendto(s: u64, buf: [*]const u8, len: i32, flags: i32, to: *const [28]u8, tolen: i32) i32;
@link_name("recvfrom") extern fn win_recvfrom(s: u64, buf: [*]u8, len: i32, flags: i32, from: *[28]u8, fromlen: *i32) i32;
@link_name("WSAIoctl") extern fn win_ioctl_u32(s: u64, code: u32, input: *const u32, in_len: u32, output: ?*anyopaque, out_len: u32, bytes: *u32, ov: ?*anyopaque, done: ?*anyopaque) i32;
@link_name("getaddrinfo") extern fn win_getaddrinfo(node: *const [256]u8, service: ?[*:0]const u8, hints: *const WinAddrInfo, res: *?*WinAddrInfo) i32;
@link_name("freeaddrinfo") extern fn win_freeaddrinfo(res: ?*WinAddrInfo) void;

// Linux（glibc）
@link_name("socket") extern fn posix_socket(af: i32, kind: i32, proto: i32) i32;
@link_name("bind") extern fn posix_bind(fd: i32, addr: *const anyopaque, len: u32) i32;
@link_name("listen") extern fn posix_listen(fd: i32, backlog: i32) i32;
@link_name("connect") extern fn posix_connect(fd: i32, addr: *const anyopaque, len: u32) i32;
@link_name("recv") extern fn posix_recv(fd: i32, buf: [*]u8, len: usize, flags: i32) isize;
@link_name("send") extern fn posix_send(fd: i32, buf: [*]const u8, len: usize, flags: i32) isize;
@link_name("setsockopt") extern fn posix_setsockopt(fd: i32, level: i32, name: i32, val: *const anyopaque, len: u32) i32;
@link_name("getsockname") extern fn posix_getsockname(fd: i32, addr: *[28]u8, len: *u32) i32;
@link_name("sendto") extern fn posix_sendto(fd: i32, buf: [*]const u8, len: usize, flags: i32, to: *const [28]u8, tolen: u32) isize;
@link_name("recvfrom") extern fn posix_recvfrom(fd: i32, buf: [*]u8, len: usize, flags: i32, from: *[28]u8, fromlen: *u32) isize;
@link_name("getaddrinfo") extern fn posix_getaddrinfo(node: *const [256]u8, service: ?[*:0]const u8, hints: *const PosixAddrInfo, res: *?*PosixAddrInfo) i32;
@link_name("freeaddrinfo") extern fn posix_freeaddrinfo(res: ?*PosixAddrInfo) void;
@link_name("close") extern fn posix_close(fd: i32) i32;
