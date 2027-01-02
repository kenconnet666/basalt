//*
网络（std.md 第 3.3 节）：TCP 的监听、接受、连接、收发和地址。等 IO 的经 Io：阻塞版直接调系统，事件版交给 IOCP / io_uring。

    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));   // 端口给 0：系统挑一个，l.port() 拿到
    // 用完后调用 l.close(fs)，提前返回也要释放。
    const c = try l.accept(fs);
    // 用完后调用 c.close(fs)，提前返回也要释放。
    const n = try c.read(fs, &buf);                                      // 0：对方关了
    try c.write_all(fs, buf[0..n]);
    const m = c.read_within(fs, &buf, .from_secs(5));                    // 最多等 5 秒：error.timed_out

边界：TCP_NODELAY 默认开；Linux 写给已经关了的对方不发 SIGPIPE（MSG_NOSIGNAL），返回 error.connection_reset；监听的套接字
开 SO_REUSEADDR（Linux；Windows 的这个选项意思不一样，不开）；Windows 第一次用时 WSAStartup（不 WSACleanup，进程结束时收）。
DNS：io.lookup(io, a, "example.com", 443, .from_secs(5)) 在另一个线程上调 getaddrinfo（io.run_blocking，事件版不卡循环）。
UDP：io.UdpSocket.bind / send_to / recv_from（事件版 Windows 是 WSASendTo / WSARecvFrom，Linux 是 io_uring 的 SENDMSG / RECVMSG）。
本地的流套接字：io.LocalListener / LocalStream（两个平台都是 AF_UNIX，按路径）。
还没做：IPv4 / IPv6 双栈监听。
*//

import builtin;
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import std.core.time;
import std.sys;
import std.core.collections.{RawList};
import ..fs.{Io};
import ..fs.{run_blocking};
import std.core.io.{BufferedWriter, Reader, Writer};
pub import .links.{own_address, own_addresses, OwnAddress, LinkKind};

// IPv4 / IPv6 地址 + 端口（不查 DNS）
@derive(.eq, .hash)
@also_called("Ip", "IpAddr", "IpAddress", "SocketAddr", "SocketAddress", "InetAddress", "Endpoint", "NetAddr")
pub const Address = struct {
    pub const json_text = true; // JSON、TOML 里是一段文字："127.0.0.1:8080"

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

    /// 0.0.0.0：绑它是这台机器的每个网卡都收（只给本机用的绑 localhost）；端口写 0 由系统挑
    @also_called("unspecified", "all_interfaces", "wildcard", "any_ip4", "inaddr_any")
    pub fn any(port: u16) Address { return ip4(0, 0, 0, 0, port); }

    /// 这个局域网里的每一台（255.255.255.255）：UDP 往它发以前先 allow_broadcast
    @also_called("broadcast_address", "inaddr_broadcast")
    pub fn broadcast(port: u16) Address { return ip4(255, 255, 255, 255, port); }

    /// 是不是组播的地址（224.x～239.x、ff..::）：UdpSocket.join 加入的那种
    pub fn is_multicast(self: Address) bool { return if (self.v6) self.ip[0] == 0xff else self.ip[0] >> 4 == 14; }

    pub fn localhost(port: u16) Address {
        return ip4(127, 0, 0, 1, port);
    }

    /// "1.2.3.4:80"、"[::1]:80"，也认光是 IP 的 "1.2.3.4"、"::1"、"[::1]"（端口是 0）；:: 能省写。写错是 null。
    /// 名字（localhost、example.com）不认：查它用 lookup
    pub fn parse(s: []const u8) ?Address {
        if (s.starts_with("[")) {
            const close = s.index_of_byte(']') ?? return null;
            const rest = s[close + 1 ..];
            if (rest.len != 0 and rest[0] != ':') return null;
            const port = if (rest.len == 0) 0 as u16 else parse_port(rest[1..]) ?? return null;
            return parse_v6(s[1..close], port);
        }
        const colon = s.index_of_byte(':') ?? return parse_v4(s, 0);
        if (s[colon + 1 ..].index_of_byte(':') != null) return parse_v6(s, 0); // 几个冒号又没有方括号：光是 IPv6
        return parse_v4(s[0..colon], parse_port(s[colon + 1 ..]) ?? return null);
    }

    /// 同一个地址不带端口，写出来只有 IP：日志、X-Forwarded-For、按来的人限速（req.remote().!.host()）
    @also_called("ip_text", "without_port", "ip_only", "to_ip", "ip_string", "hostname")
    pub fn host(self: Address) Address {
        return .{ .v6 = self.v6, .ip = self.ip, .port = 0 };
    }

    /// 写成 parse 认的样子：1.2.3.4:80、[::1]:80；端口是 0 的只写 IP。IPv6 照 RFC 5952：小写、最长的一串 0 省成 ::
    pub fn format(self: Address, w: Writer) !void {
        if (!self.v6) {
            try w.print($"{self.ip[0]}.{self.ip[1]}.{self.ip[2]}.{self.ip[3]}");
            if (self.port != 0) try w.print($":{self.port}");
            return;
        }
        var groups: [8]u16 = undefined;
        for *g, k in &groups, [0..) { g.* = (self.ip[k * 2] as u16) << 8 | self.ip[k * 2 + 1]; }
        var gap: usize = 8; // 省掉的那一串 0 从第几组起、几组（一组的不省）
        var long: usize = 1;
        var k: usize = 0;
        while (k < 8) {
            var n: usize = 0;
            while (k + n < 8 and groups[k + n] == 0) n += 1;
            if (n > long) {
                gap = k;
                long = n;
            }
            k += n + 1;
        }
        if (self.port != 0) try w.write("[");
        k = 0;
        while (k < 8) {
            if (k == gap) {
                try w.write("::");
                k += long;
                continue;
            }
            if (k != 0 and k != gap + long) try w.write(":");
            try w.print($"{groups[k]:x}");
            k += 1;
        }
        if (self.port != 0) try w.print($"]:{self.port}");
    }

    fn parse_v6(s: []const u8, port: u16) ?Address {
        var a = Address{ .v6 = true, .ip = #zero([16]u8), .port };
        return if (parse_ip6(s, &a.ip)) a else null;
    }

    fn parse_v4(s: []const u8, port: u16) ?Address {
        var a = Address{ .v6 = false, .ip = #zero([16]u8), .port };
        var part: usize = 0;
        var value: u32 = 0;
        var digits: u32 = 0;
        for c in s {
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

extern fn bs_error_about(text: [*]const u8, n: usize) void;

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
            const d = (ascii.hex_value(s[i]) ?? return false) as u32;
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
在另一个线程上查（getaddrinfo 是阻塞的）；查不到是 error.address_not_available。
within：最多等多久，到了还没查完是 error.timed_out（不给的照系统的：DNS 不通时要等二十几秒，也不响应取消）
*//
pub fn lookup(io: Io, a: mem.Allocator, host: []const u8, port: u16, within: ?time.Duration = null) ![]Address {
    if (simulated) |n| return n.look_up(a, host, port);
    if (within) |d| return Asked.wait_for(io, a, host, port, d);
    const theirs = mem.c_allocator(); // 查的那个线程不碰 a：循环上别的协程也许正用着同一个区
    const got = try run_blocking(io, lookup_sync, .{ theirs, host, port });
    defer mem.free(theirs, got);
    return mem.dupe(a, Address, got);
}

// 限时查的一次：系统的 getaddrinfo 打不断（DNS 不通时一等二十几秒），放到单独的线程上；到点了这边先走，那个线程查完自己收尾。
// 两边各拿着一份：后走的放。等的这边一小会儿一小会儿地看——不让那个线程来叫，它查完时这边的事件循环可能已经收掉了
const Asked = struct {
    host: [256]u8, len: usize, port: u16,
    got: ?[]Address = null, // 查到的
    why: anyerror = error.address_not_available, // 没查到的
    done: u32 = 0,
    holders: u32 = 2,

    fn wait_for(io: Io, a: mem.Allocator, host: []const u8, port: u16, d: time.Duration) ![]Address {
        if (host.len > 255) return error.address_not_available;
        const own = mem.c_allocator();
        const self = mem.create(own, Asked);
        self.* = .{ .host = undefined, .len = host.len, .port };
        mem.copy(&self.host, host);
        defer self.let_go();
        if (thread.spawn(own, .{ .name = "dns" }, Asked.run, .{self})) |t| {
            var it = t;
            it.detach();
        } else |_| Asked.run(self); // 起不了线程：就在这里查
        const begun = time.Instant.now();
        while (#atomic_load(&self.done, .acquire) == 0) {
            const spent = begun.elapsed().ns;
            if (spent >= d.ns) return error.timed_out;
            try io.sleep(.from_ns((spent / 8).clamp(100_000, 10_000_000))); // 等得越久看得越稀，最多十毫秒；被取消了也马上走
        }
        if (self.got) |xs| return mem.dupe(a, Address, xs);
        bs_error_about(host.ptr, host.len); // 那个线程上记的带不过来
        return self.why;
    }

    fn run(self: *Asked) void {
        if (lookup_sync(mem.c_allocator(), self.host[0..self.len], self.port)) |xs| self.got = xs else |e| self.why = e;
        #atomic_store(&self.done, 1, .release);
        self.let_go();
    }

    fn let_go(self: *Asked) void {
        if (#atomic_rmw(&self.holders, .sub, 1, .acq_rel) != 1) return;
        if (self.got) |xs| mem.free(mem.c_allocator(), xs);
        mem.destroy(mem.c_allocator(), self);
    }
};

// 同 lookup，在调用的线程上查
pub fn lookup_sync(a: mem.Allocator, host: []const u8, port: u16) ![]Address {
    errdefer bs_error_about(host.ptr, host.len); // 查不到：说是哪个名字
    if (host.len == 0 or host.len >= 256) return error.address_not_available;
    var name: [256]u8 = undefined;
    for c, i in host, [0..) {
        if (c == 0) return error.address_not_available;
        name[i] = c;
    }
    name[host.len] = 0;
    var out: RawList(Address) = .{};
    errdefer out.deinit(a);
    try sock_lookup(a, &name, port, &out); // 按系统：sock.windows.bsl / sock.posix.bsl（getaddrinfo）
    if (out.items.len == 0) return error.address_not_available;
    return out.to_owned_slice(a);
}

// sockaddr_in / sockaddr_in6 → Address，端口换成 port（别的地址族是 null）
pub fn from_sockaddr(sa: ?*const [28]u8, port: u16) ?Address {
    const b = sa ?? return null;
    var addr = sockaddr_address(b) ?? return null;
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

// 不经 Io 的那几样（绑的端口、两头的地址、只关写的一头、查名字）在模拟的网络里怎么做：io.SimIo 跑的时候指着它的（set_simulated）
pub const Simulated = interface {
    fn address_of(self: *Self, s: Socket, remote: bool) !Address;
    fn finish_writing(self: *Self, s: Socket) void;
    fn abort(self: *Self, s: Socket) void;
    fn look_up(self: *Self, a: mem.Allocator, host: []const u8, port: u16) ![]Address;
};

threadlocal var simulated: ?Simulated = null;

// 换上，返回原来的
pub fn set_simulated(s: ?Simulated) ?Simulated {
    const was = simulated;
    simulated = s;
    return was;
}

// 握手做完、还没 accept 的最多排几个：排满了新来的握手包被丢掉，那边要等一秒才重传（原来是 128，几百个连接一起来时最慢的
// 一次要一秒多；2027-01-01 压测量出来的）。Linux 上再照系统的上限截（net.core.somaxconn，5.4 起默认 4096）
const waiting: i32 = 4096;

/// 听着一个 TCP 端口。只要“每个连进来的跑一份”的话，io.serve 一行就够
@also_called("Listener", "ServerSocket", "TcpServer")
pub const TcpListener = struct {
    sock: Socket,

    /// 在 addr 上监听（端口给 0 时系统挑一个）
    @also_called("bind", "create", "open")
    pub fn listen(io: Io, addr: Address) !TcpListener {
        return .{ .sock = try io.tcp_listen(addr) };
    }

    // 等一个连进来的
    pub fn accept(self: TcpListener, io: Io) !TcpStream {
        return .{ .sock = try io.tcp_accept(self.sock) };
    }

    // 实际监听的端口
    pub fn port(self: TcpListener) !u16 {
        return local_port(self.sock);
    }

    /// 在哪个地址上听着（端口给 0 的，这里是系统挑的那个）：打日志、测试里连自己
    @also_called("address", "addr", "local_addr", "local_address", "getsockname", "bound_address", "listen_address")
    pub fn local(self: TcpListener) !Address {
        return end_of(self.sock, false);
    }

    @releases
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

    pub fn listen(io: Io, path: []const u8) !LocalListener {
        var l = LocalListener{ .sock = undefined, .path = #zero([108]u8), .path_len = path.len };
        if (path.len == 0 or path.len >= 108) return error.address_not_available;
        for c, i in path, [0..) { l.path[i] = c; }
        l.sock = try io.local_listen(path);
        return l;
    }

    pub fn accept(self: LocalListener, io: Io) !LocalStream {
        return .{ .sock = try io.local_accept(self.sock) };
    }

    // 关掉、删掉套接字文件
    @releases
    pub fn close(self: LocalListener, io: Io) void {
        io.close_socket(self.sock);
        io.delete(self.path[0..self.path_len]) catch {};
    }
};

pub const LocalStream = struct {
    sock: Socket,

    /// 当字节流用（BufferedReader、print、TLS 要的 Reader / Writer）：var st = s.stream(io); … st.reader()、st.writer()
    @also_called("reader", "writer", "get_reader", "get_writer")
    pub fn stream(self: LocalStream, io: Io) Stream(LocalStream) {
        return .{ .s = self, .io };
    }

    pub fn connect(io: Io, path: []const u8) !LocalStream {
        return .{ .sock = try io.local_connect(path) };
    }

    // 收进 buf，返回收了几个；0 是对方关了
    pub fn read(self: LocalStream, io: Io, buf: []u8) !usize {
        return io.sock_recv(self.sock, buf);
    }

    /// 读满 buf；没读满对面就关了是 error.end_of_stream。一段段零碎地读（按行、先看头再看身子）用 io.stream 包一层带缓冲的
    @also_called("read_full", "read_all", "recv_all", "recv_exact", "read_exactly", "read_n", "read_at_least")
    pub fn read_exact(self: LocalStream, io: Io, buf: []u8) !void {
        var got: usize = 0;
        while (got < buf.len) {
            const n = try io.sock_recv(self.sock, buf[got..]);
            if (n == 0) return error.end_of_stream;
            got += n;
        }
    }

    // 同 read，最多等 d：timed_out
    pub fn read_within(self: LocalStream, io: Io, buf: []u8, d: time.Duration) !usize {
        return io.sock_recv_within(self.sock, buf, d);
    }

    pub fn write(self: LocalStream, io: Io, data: []const u8) !usize {
        return io.sock_send(self.sock, data);
    }

    pub fn write_within(self: LocalStream, io: Io, data: []const u8, d: time.Duration) !usize {
        return io.sock_send_within(self.sock, data, d);
    }

    pub fn write_all(self: LocalStream, io: Io, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) done += (try io.sock_send(self.sock, data[done..]));
    }

    @releases
    pub fn close(self: LocalStream, io: Io) void {
        io.close_socket(self.sock);
    }
};

// sockaddr_un：AF_UNIX（两个平台都是 1）+ 以 0 结尾的路径
pub const UnixAddr = struct { bytes: [110]u8, len: i32 };

pub fn unix_sockaddr(path: []const u8) !UnixAddr {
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
pub fn new_local_socket() !Socket {
    return new_socket_af(1, sock_stream, 0); // AF_UNIX
}

pub fn local_listen_sync(path: []const u8) !Socket {
    var u = try unix_sockaddr(path);
    const s = try new_local_socket();
    errdefer close_sock(s);
    if (sock_bind(s, &u.bytes, u.len) != 0) { return last_error(); };
    if (sock_listen(s, waiting) != 0) { return last_error(); };
    return s;
}

pub fn local_accept_sync(l: Socket) !Socket {
    while (true) {
        const fd = sock_accept(l);
        if (fd >= 0) return Socket{ .handle = fd };
        if (sock_unlistened()) return error.closed;
        if (!sock_interrupted()) return last_error();
    }
}

pub fn local_connect_sync(path: []const u8) !Socket {
    var u = try unix_sockaddr(path);
    const s = try new_local_socket();
    errdefer close_sock(s);
    while (true) {
        if (sock_connect(s, &u.bytes, u.len) == 0) { return s; };
        if (!sock_interrupted()) { return last_error(); }; // EINTR（只有 POSIX 会）：再来
    }
}

// 收到的一个数据报：长度（缓冲小了时是缓冲的长度，多出来的丢掉）和发来的地址
pub const Datagram = struct { len: usize, from: Address };

// UDP：绑一个地址（端口给 0 让系统挑），send_to / recv_from 一次一个数据报。
// Windows 上关掉了“发给没开的端口以后下一次收报 WSAECONNRESET”（SIO_UDP_CONNRESET），和 Linux 一样不报
/// hops：最多过几个路由器，1 是不出这个局域网；echo：自己这台机器上加入了的收不收得到；on：从哪块网卡发（它的地址，只管 IPv4）
pub const MulticastOptions = struct { hops: u8 = 1, echo: bool = true, on: ?Address = null };

// 加入、离开组播组（which 是 cast4 / cast6 里的第几个）：ip_mreq 是组和网卡的地址，ipv6_mreq 是组和网卡的号（0 是系统挑）
fn member(s: Socket, group: Address, on: ?Address, which: usize) !void {
    if (!group.is_multicast()) return error.not_multicast;
    var req = #zero([20]u8);
    mem.copy(&req, group.ip[0..if (group.v6) 16 else 4]);
    if (on) |x| if (!group.v6) mem.copy(req[4..8], x.ip[0..4]);
    const code = if (group.v6) sock_setsockopt(s, 41, cast6[which], &req, 20)
        else sock_setsockopt(s, 0, cast4[which], &req, 8);
    if (code != 0) return last_error();
    sock_only_joined(s, group.v6);
}

pub const UdpSocket = struct {
    sock: Socket,

    pub fn bind(io: Io, addr: Address) !UdpSocket {
        return .{ .sock = try io.udp_bind(addr) };
    }

    /// 同 bind，几个程序能绑同一个端口：组播的约定端口（mDNS 的 5353、SSDP 的 1900）系统自己多半也占着
    @also_called("bind_reuse", "bind_reuse_port", "bind_reuse_address", "set_reuse_address")
    pub fn bind_shared(io: Io, addr: Address) !UdpSocket {
        return .{ .sock = try io.udp_bind_shared(addr) };
    }

    /// 能往整个局域网喊：send_to(io, 话, Address.broadcast(port))，开着那个端口的每一台都收得到。不先说一声系统不让发
    @also_called("set_broadcast", "enable_broadcast", "broadcast")
    pub fn allow_broadcast(self: UdpSocket) !void {
        var one: i32 = 1;
        if (sock_setsockopt(self.sock, broadcast_opt[0], broadcast_opt[1], &one, 4) != 0) return last_error();
    }

    /// 加入一个组播组：发给 group（端口要和绑的一样）的都收得到——在局域网里互相找（mDNS 是 224.0.0.251:5353，SSDP 是
    /// 239.255.255.250:1900），比广播省，没加入的机器不理。on 是走哪块网卡（它的地址，见 io.own_addresses；只管 IPv4），不写系统挑。
    /// 绑 Address.any(port)（只在 Windows 上能绑网卡自己的地址）
    @also_called("join_multicast", "join_group", "add_membership", "join_multicast_v4", "join_multicast_group")
    pub fn join(self: UdpSocket, group: Address, on: ?Address = null) !void {
        return member(self.sock, group, on, 3);
    }

    /// 离开（关掉套接字自然就离开了）
    @also_called("leave_multicast", "leave_group", "drop_membership")
    pub fn leave(self: UdpSocket, group: Address, on: ?Address = null) !void {
        return member(self.sock, group, on, 4);
    }

    /// 往组播组发的时候怎么发
    @also_called("set_multicast_ttl", "set_multicast_loop", "set_multicast_interface")
    pub fn multicast(self: UdpSocket, o: MulticastOptions) !void {
        const v6 = (try self.local()).v6;
        const opts = if (v6) &cast6 else &cast4;
        const level: i32 = if (v6) 41 else 0; // IPPROTO_IPV6、IPPROTO_IP
        var hops = o.hops as i32;
        var echo = o.echo as i32;
        if (sock_setsockopt(self.sock, level, opts[1], &hops, 4) != 0) return last_error();
        if (sock_setsockopt(self.sock, level, opts[2], &echo, 4) != 0) return last_error();
        if (o.on) |x| if (!v6) {
            var ip = x.ip;
            if (sock_setsockopt(self.sock, level, opts[0], &ip, 4) != 0) return last_error();
        };
    }

    // 发一个数据报给 to，返回发了几个字节
    @also_called("send", "sendto", "write_to")
    pub fn send_to(self: UdpSocket, io: Io, data: []const u8, to: Address) !usize {
        return io.udp_send_to(self.sock, data, to);
    }

    // 收一个数据报
    @also_called("receive", "recv", "recvfrom", "receive_from", "read_from", "recv_msg")
    pub fn recv_from(self: UdpSocket, io: Io, buf: []u8) !Datagram {
        return io.udp_recv_from(self.sock, buf);
    }

    /// 同 recv_from，最多等 d：到了还没有来的报 timed_out
    @also_called("recv_timeout", "set_read_timeout", "receive_within", "receive_timeout")
    pub fn recv_from_within(self: UdpSocket, io: Io, buf: []u8, d: time.Duration) !Datagram {
        return io.udp_recv_from_within(self.sock, buf, d);
    }

    /// 自己这头的地址（绑的端口是 0 时，系统挑的那个在这里）
    @also_called("local_addr", "local_address", "getsockname")
    pub fn local(self: UdpSocket) !Address {
        return end_of(self.sock, false);
    }

    // 实际绑的端口
    pub fn port(self: UdpSocket) !u16 {
        return local_port(self.sock);
    }

    @releases
    pub fn close(self: UdpSocket, io: Io) void {
        io.close_socket(self.sock);
    }
};

/// 一条 TCP 连接，用 io.connect(主机, 端口) 连；要能当 reader() / writer() 用的是 connect 给的那个
@also_called("Conn", "TcpConnection")
pub const TcpStream = struct {
    sock: Socket,

    /// 当字节流用（BufferedReader、print、TLS 要的 Reader / Writer）：var st = s.stream(io); … st.reader()、st.writer()
    @also_called("reader", "writer", "get_reader", "get_writer")
    pub fn stream(self: TcpStream, io: Io) Stream(TcpStream) {
        return .{ .s = self, .io };
    }

    pub fn connect(io: Io, addr: Address) !TcpStream {
        errdefer {
            var buf: [80]u8 = undefined;
            if (fmt.buf_print(&buf, $"{addr}")) |s| bs_error_about(s.ptr, s.len) else |_| {} // 连不上：说是哪个
        }
        return reach_out(io, addr, null);
    }

    /// 同 connect，最多等 d：到了还没连上的报 timed_out（不给的话照系统的，二十秒到两分钟）
    @also_called("connect_timeout")
    pub fn connect_within(io: Io, addr: Address, d: time.Duration) !TcpStream {
        errdefer {
            var buf: [80]u8 = undefined;
            if (fmt.buf_print(&buf, $"{addr}")) |s| bs_error_about(s.ptr, s.len) else |_| {}
        }
        return reach_out(io, addr, d);
    }

    // 收进 buf，返回收了几个；0 是对方关了
    pub fn read(self: TcpStream, io: Io, buf: []u8) !usize {
        return io.sock_recv(self.sock, buf);
    }

    /// 读满 buf；没读满对面就关了是 error.end_of_stream。一段段零碎地读（按行、先看头再看身子）用 io.stream 包一层带缓冲的
    @also_called("read_full", "read_all", "recv_all", "recv_exact", "read_exactly", "read_n", "read_at_least")
    pub fn read_exact(self: TcpStream, io: Io, buf: []u8) !void {
        var got: usize = 0;
        while (got < buf.len) {
            const n = try io.sock_recv(self.sock, buf[got..]);
            if (n == 0) return error.end_of_stream;
            got += n;
        }
    }

    // 同 read，最多等 d：到了还没有来的报 timed_out，连接照常能用（请求要不要接着等、要不要放弃由调用的人定）
    pub fn read_within(self: TcpStream, io: Io, buf: []u8, d: time.Duration) !usize {
        return io.sock_recv_within(self.sock, buf, d);
    }

    // 发一些，返回发了几个
    pub fn write(self: TcpStream, io: Io, data: []const u8) !usize {
        return io.sock_send(self.sock, data);
    }

    // 同 write，最多等 d（对面一直不收）：报了 timed_out 的连接只能关掉
    pub fn write_within(self: TcpStream, io: Io, data: []const u8, d: time.Duration) !usize {
        return io.sock_send_within(self.sock, data, d);
    }

    pub fn write_all(self: TcpStream, io: Io, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) done += (try io.sock_send(self.sock, data[done..]));
    }

    /// 这头写完了（对面读到的是结束），还能接着读：等对面收尾、慢慢关用
    @also_called("shutdown", "shutdown_write", "close_write")
    pub fn finish_writing(self: TcpStream) void {
        if (simulated) |n| n.finish_writing(self.sock) else sock_finish_writing(self.sock);
    }

    /// 马上断开，收和发都别等了：正等着的立刻回来（收到的是结束，或者 connection_reset）。给别的协程、线程用——对面一直不收、
    /// 说好的时间到了；自己用完了是 close，叫过它的也还要 close
    @also_called("terminate", "force_close", "shutdown_both", "kill", "destroy")
    pub fn abort(self: TcpStream) void {
        if (simulated) |n| n.abort(self.sock) else sock_abort(self.sock);
    }

    /// 对面是谁：记日志、按来的地方限速用
    @also_called("peer_addr", "peer_address", "remote_addr", "remote_address", "getpeername")
    pub fn remote(self: TcpStream) !Address {
        return end_of(self.sock, true);
    }

    /// 自己这头的地址
    @also_called("local_addr", "local_address", "getsockname")
    pub fn local(self: TcpStream) !Address {
        return end_of(self.sock, false);
    }

    @releases
    pub fn close(self: TcpStream, io: Io) void {
        io.close_socket(self.sock);
    }
};

//*
套接字当 io.Reader / io.Writer 用（协议的包只收这两个接口，std.md 第 6 节）：TcpStream、LocalStream 这样有
read(io, buf) / write_all(io, data) 的都行。网络的错误变成 read_failed / write_failed，原来的在 failure 里；被取消的照旧是 canceled。

    var conn = io.stream(s, fs);
    var srv = http.Server.init(a, conn.reader(), conn.writer());

限时三种，都不给就一直等：deadline 是到哪一刻为止（整个一来一回最多多久），stall 是一次读、写最多等多久（对面不动了），
write_stall 只管写（收一条消息等多久都行、可发出去的对面总得收）。
到了时间 failure 是 timed_out。S 没有 read_within / write_within 的不管它们。
*//
pub const Stream(S: type) = struct {
    s: S,
    io: Io,
    failure: ?anyerror = null,
    deadline: ?time.Instant = null,
    stall: ?time.Duration = null,
    write_stall: ?time.Duration = null,
    is_open: bool = true,
    /// 服务里的连接（io.serve、http.serve）：正空等着对面开口，没有说到一半的事——服务要停时马上断开它。handle 自己设
    idle: bool = false,
    /// 服务要停了（ServeOptions.stop）：说完手上的就别再等下一句
    stopping: bool = false,

    /// 关掉（再关一次不做什么）
    pub fn close(self: *Self) void {
        if (self.is_open) self.s.close(self.io);
        self.is_open = false;
    }

    /// 马上断开，别的协程正等着的收、发立刻回来（见 TcpStream.abort）。自己还要 close
    pub fn abort(self: *Self) void {
        if (comptime #has_method(S, "abort")) { if (self.is_open) self.s.abort(); }
    }

    pub fn read(self: *Self, buf: []u8) !usize {
        return self.take(buf) catch |e| {
            self.failure = e;
            return if (e == error.canceled) e else error.read_failed; // 所在的协程被取消了：不是网络出了错，原样交出去
        };
    }

    /// 全发出去（一次给不完的接着给）
    @also_called("write_all", "send", "send_all", "sendall")
    pub fn write(self: *Self, data: []const u8) !void {
        self.give(data) catch |e| {
            self.failure = e;
            return if (e == error.canceled) e else error.write_failed;
        };
    }

    /// 拼好了一次发出去：conn.print($"{n} bytes\n")。经 writer().print 的是一段一段写，小包一个接一个（TCP_NODELAY 开着）
    pub fn print(self: *Self, s: fmt.Interp) !void {
        var buf: [1024]u8 = undefined;
        var w = BufferedWriter.init(self.writer(), &buf);
        try w.print(s);
        return w.flush();
    }

    fn take(self: *Self, buf: []u8) !usize {
        if (comptime #has_method(S, "read_within")) {
            if (try self.room(self.stall)) |d| return self.s.read_within(self.io, buf, d);
        }
        return self.s.read(self.io, buf);
    }

    fn give(self: *Self, data: []const u8) !void {
        if (comptime #has_method(S, "write_within")) {
            var rest = data;
            while (rest.len != 0) {
                const d = (try self.room(self.stall ?? self.write_stall)) ?? return self.s.write_all(self.io, rest);
                rest = rest[(try self.s.write_within(self.io, rest, d))..];
            }
            return;
        }
        return self.s.write_all(self.io, data);
    }

    // 这一次最多等多久；没有限的是 null，已经到时间了是 timed_out
    fn room(self: *const Self, stall: ?time.Duration) !?time.Duration {
        const end = self.deadline ?? return stall;
        const now = time.Instant.now();
        if (now.ns >= end.ns) return error.timed_out;
        const left = time.Duration{ .ns = end.ns - now.ns };
        const most = stall ?? return left;
        return if (most < left) most else left;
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

/// 连到 host 的 port：host 是名字或者 IP，一个名字有几个地址的挨个试。给的就是能读写的（同 serve 交给 handle 的那种），用完 close：
///     var conn = try io.connect(fs, "example.com", 80);
///     defer conn.close();
///     try conn.write("GET / HTTP/1.0\r\n\r\n");
/// within：查名字、连上一共最多等多久，到了还没连上是 timed_out（不给的照系统的，二十秒到两分钟）
@also_called("dial", "connect_tcp", "tcp_connect", "create_connection", "open_connection", "connect_to_host")
pub fn connect(io: Io, host: []const u8, port: u16, within: ?time.Duration = null) !Stream(TcpStream) {
    if (Address.parse(host)) |ip| {
        var addr = ip;
        addr.port = port;
        return stream(try reach(io, addr, within), io);
    }
    const a = mem.c_allocator();
    const begun = time.Instant.now();
    const all = try lookup(io, a, host, port, within);
    defer mem.free(a, all);
    // localhost 在 Windows 上先给 ::1，那边没人听时要等两秒才说连不上：先试 IPv4 的
    if (host == "localhost") all.sort_by(|x, y| => !x.v6 and y.v6);
    var last: anyerror = error.address_not_available;
    for addr in all {
        const left: ?time.Duration = if (within) |d| .{ .ns = d.ns -| begun.elapsed().ns } else null;
        if (left) |d| if (d.ns == 0) return error.timed_out;
        if (reach(io, addr, left)) |s| return stream(s, io) else |e| {
            if (e == error.canceled) return e;
            last = e;
        }
    }
    return last;
}

// 连上 addr。连本机一个没人听的端口时，系统给自己这头挑的端口可能正好就是它：两头同时打开，自己连上了自己
// （Linux 上连一个临时端口约六万分之一，TcpStream.connect 试出来的）。当没人听算（同 Go）：不然等服务起来的循环
// 不光以为连上了，还占住那个端口，服务再也起不来
fn reach_out(io: Io, addr: Address, within: ?time.Duration) !TcpStream {
    for _ in [0..3) {
        const s = TcpStream{ .sock = try if (within) |d| io.tcp_connect_within(addr, d) else io.tcp_connect(addr) };
        if (!itself(s)) return s;
        s.close(io);
    }
    return error.connection_refused;
}

fn itself(s: TcpStream) bool {
    const here = s.local() catch return false;
    const there = s.remote() catch return false;
    return here.port == there.port and here.v6 == there.v6 and here.ip[0..].eql(there.ip[0..]);
}

fn reach(io: Io, addr: Address, within: ?time.Duration) !TcpStream {
    const d = within ?? return TcpStream.connect(io, addr);
    return TcpStream.connect_within(io, addr, d);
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
pub fn new_socket(v6: bool) !Socket {
    return new_socket_af(ip_family(v6), sock_stream, 6); // IPPROTO_TCP
}

pub fn ip_family(v6: bool) i32 {
    return if (!v6) 2 else af_inet6; // AF_INET / AF_INET6（三个系统各是各的）
}

// 新的套接字：af 是地址族（AF_INET / AF_INET6 / AF_UNIX）、kind 是 SOCK_STREAM / SOCK_DGRAM、proto 是 IPPROTO_TCP / UDP / 0
// （强制内联：只是调一下系统；几个调用方都不内联的话第一遍 O2 留着它、第二遍才内联掉，o2-again 报）
@inline(.always)
pub fn new_socket_af(af: i32, kind: i32, proto: i32) !Socket {
    return sock_open(af, kind, proto);
}

// 建 UDP 套接字、绑地址
pub fn udp_bind_sync(addr: Address, shared: bool = false) !Socket {
    const s = try new_socket_af(ip_family(addr.v6), sock_dgram, 17); // IPPROTO_UDP
    errdefer close_sock(s);
    if (shared) sock_share_port(s);
    try bind_sock(s, addr);
    sock_udp_setup(s); // Windows：关掉 SIO_UDP_CONNRESET
    return s;
}

pub fn send_to_sync(s: Socket, data: []const u8, to: Address) !usize {
    var sa = to_sockaddr(to);
    const n = #min(data.len, 0x40000000);
    while (true) {
        const r = sock_sendto(s, data.ptr, n, &sa.bytes, sa.len);
        if (r >= 0) return r as usize;
        if (!again(s, true)) return stopped();
    }
}

pub fn recv_from_sync(s: Socket, buf: []u8) !Datagram {
    var sa = #zero([28]u8);
    const n = #min(buf.len, 0x40000000);
    while (true) {
        const r = sock_recvfrom(s, buf.ptr, n, &sa); // 缓冲小了时是缓冲的长度（多出来的丢掉）
        if (r == 0 and sockaddr_address(&sa) == null) return error.closed; // 空的数据报也有来处：没有的是这头关了
        if (r >= 0) return Datagram{ .len = r as usize, .from = sockaddr_address(&sa) ?? Address.ip4(0, 0, 0, 0, 0) };
        if (!again(s, false)) return stopped();
    }
}

// 绑地址（ConnectEx 前要先绑一个任意地址、端口 0）
pub fn bind_sock(s: Socket, addr: Address) !void {
    var sa = to_sockaddr(addr);
    if (sock_bind(s, &sa.bytes, sa.len) != 0) return last_error();
}

pub fn set_nodelay(s: Socket) void {
    var one: i32 = 1;
    _ = sock_setsockopt(s, 6, 1, &one, 4); // IPPROTO_TCP、TCP_NODELAY
}

pub fn tcp_listen_sync(addr: Address) !Socket {
    const s = try new_socket(addr.v6);
    sock_listen_setup(s); // POSIX：SO_REUSEADDR
    var sa = to_sockaddr(addr);
    if (sock_bind(s, &sa.bytes, sa.len) != 0) { return last_error(); };
    if (sock_listen(s, waiting) != 0) { return last_error(); };
    return s;
}

pub fn tcp_accept_sync(l: Socket) !Socket {
    while (true) {
        const fd = sock_accept(l);
        if (fd >= 0) {
            const r = Socket{ .handle = fd };
            set_nodelay(r);
            return r;
        }
        if (sock_unlistened()) return error.closed;
        if (!sock_interrupted()) return last_error(); // EINTR：重试
    }
}

// 限时的：先不等地连，等到能写（或者出错）再看成没成
pub fn connect_within_sync(addr: Address, d: time.Duration) !Socket {
    const s = try new_socket(addr.v6);
    errdefer close_sock(s);
    var sa = to_sockaddr(addr);
    sock_set_nonblock(s, true);
    if (sock_connect(s, &sa.bytes, sa.len) != 0) {
        if (!sock_would_block()) return last_error();
        const ready = sys.wait_writable(s.handle, whole_ms(d));
        if (ready < 0) return last_error();
        if (ready == 0) return error.timed_out;
        const e = sock_held_error(s);
        if (e != 0) return net_error_code(e);
    }
    sock_set_nonblock(s, false);
    set_nodelay(s);
    return s;
}

pub fn tcp_connect_sync(addr: Address) !Socket {
    const s = try new_socket(addr.v6);
    errdefer close_sock(s);
    var sa = to_sockaddr(addr);
    while (sock_connect(s, &sa.bytes, sa.len) != 0) {
        if (!sock_interrupted()) { return last_error(); };
    }
    set_nodelay(s);
    return s;
}

// 收发没成，要不要再来一次：被信号打断了；或者套接字是不等的（macOS 上事件循环发过东西的，readiness.posix.bsl），等到能做了再来
fn again(s: Socket, out: bool) bool {
    if (sock_interrupted()) return true;
    if (!sock_not_ready(s)) return false;
    _ = if (out) sys.wait_writable(s.handle, -1) else sys.wait_readable(s.handle, -1); // 等不成的：再做一次，拿到真的错
    return true;
}

pub fn recv_sync(s: Socket, buf: []u8) !usize {
    const n = #min(buf.len, 0x40000000);
    while (true) {
        const r = sock_recv(s, buf.ptr, n);
        if (r >= 0) return r as usize;
        if (!again(s, false)) return stopped();
    }
}

// 等到有东西收（或者对方关了、出错了：收的时候就知道），最多 d
pub fn recv_within_sync(s: Socket, buf: []u8, d: time.Duration) !usize {
    try readable_within(s, d);
    return recv_sync(s, buf);
}

pub fn recv_from_within_sync(s: Socket, buf: []u8, d: time.Duration) !Datagram {
    try readable_within(s, d);
    return recv_from_sync(s, buf);
}

fn readable_within(s: Socket, d: time.Duration) !void {
    const ready = sys.wait_readable(s.handle, whole_ms(d));
    if (ready < 0) return last_error();
    if (ready == 0) return error.timed_out;
}

// poll 的毫秒：往上取整（不到一毫秒的也等一下）
fn whole_ms(d: time.Duration) i32 {
    return #min((d.ns +| 999999) / 1000000, 0x7FFFFFFF) as i32;
}

// 限时的：等着的 send 要全放进系统的缓冲才回来，所以换成不等的，能写多少写多少
pub fn send_within_sync(s: Socket, data: []const u8, d: time.Duration) !usize {
    const start = time.Instant.now();
    sock_set_nonblock(s, true);
    defer sock_set_nonblock(s, false);
    while (true) {
        const r = sock_send(s, data.ptr, #min(data.len, 0x40000000));
        if (r >= 0) return r as usize;
        if (!sock_would_block()) return last_error();
        const spent = start.elapsed();
        if (spent >= d) return error.timed_out;
        const ready = sys.wait_writable(s.handle, whole_ms(d - spent));
        if (ready < 0) return last_error();
        if (ready == 0) return error.timed_out;
    }
}

pub fn send_sync(s: Socket, data: []const u8) !usize {
    const n = #min(data.len, 0x40000000);
    while (true) {
        const r = sock_send(s, data.ptr, n);
        if (r >= 0) return r as usize;
        if (!again(s, true)) return stopped();
    }
}

pub fn close_sock(s: Socket) void {
    sock_close(s);
}

// 套接字绑的本地端口
pub fn local_port(s: Socket) !u16 {
    return (try end_of(s, false)).port;
}

// 套接字一头的地址（getsockname、getpeername）
pub fn end_of(s: Socket, remote: bool) !Address {
    if (simulated) |n| return n.address_of(s, remote);
    var b = #zero([28]u8);
    if ((if (remote) sock_getpeername(s, &b) else sock_getsockname(s, &b)) != 0) return last_error();
    return sockaddr_address(&b) ?? return error.address_not_available;
}

// 系统的错误号 → anyerror（Windows 是 WSA 的错误号，Linux 是 errno）
pub fn net_error_code(e: i32) anyerror {
    return sock_error_code(e);
}

fn last_error() anyerror {
    return sock_error_code(sock_error());
}

// 收、发没成：这头正被关着的说 closed
fn stopped() anyerror {
    return if (sock_closing()) error.closed else last_error();
}

// ---------------------------------------------------------------- 测试

import ..event.group.{Group};
import std.core.testing;
import std.thread;
import ..fs.{blocking};
import ..event.evented.{Evented};

test fn limited(io: Io) !void {
    const l = try TcpListener.listen(io, Address.localhost(0));
    const to = Address.localhost(try l.port());
    const s = try TcpStream.connect_within(io, to, .from_secs(5));
    defer s.close(io);
    const peer = try l.accept(io);
    defer peer.close(io);
    try #expect(try peer.remote() == try s.local() and try s.remote() == to);
    var buf: [8]u8 = undefined;
    try #expect(try s.write_within(io, "hi", .from_secs(5)) == 2 and try peer.read(io, &buf) == 2);
    // 对面一直不收：攒满了以后到时间报 timed_out
    const chunk = #splat([65536]u8, 7);
    var sent: usize = 0;
    var why: ?anyerror = null;
    while (why == null and sent < 1 << 30) {
        if (s.write_within(io, &chunk, .from_ms(40))) |n| { sent += n; } else |e| { why = e; }
    }
    try #expect(why == error.timed_out and sent > 0);
    // 流的两种限时
    var conn = stream(peer, io);
    conn.stall = .from_ms(20);
    var big: [65536]u8 = undefined;
    while (conn.failure == null) { _ = conn.read(&big) catch 0; }
    try #expect(conn.failure == error.timed_out);
    conn = stream(peer, io);
    conn.deadline = .{ .ns = 1 };
    try #expect_error(error.read_failed, conn.read(&buf));
    try #expect(conn.failure == error.timed_out);
    l.close(io);
    // 数据报的
    const u = try UdpSocket.bind(io, Address.localhost(0));
    defer u.close(io);
    try #expect_error(error.timed_out, u.recv_from_within(io, &buf, .from_ms(20)));
    _ = try u.send_to(io, "yo", Address.localhost(try u.port()));
    try #expect((try u.recv_from_within(io, &buf, .from_secs(10))).len == 2 and buf[0] == 'y');
    // 没人听的：马上说不通，不等到时间。刚关掉的端口可能被同时跑着的别的测试拿去，换几个试
    var refused = false;
    for _ in [0 as u32 .. 8) {
        const gone = try TcpListener.listen(io, Address.localhost(0));
        const nobody = Address.localhost(try gone.port());
        gone.close(io);
        if (TcpStream.connect_within(io, nobody, .from_secs(10))) |x| x.close(io)
        else |e| refused = e == error.connection_refused;
        if (refused) break;
    }
    try #expect(refused);
}

test "限时的连、发、流：到时间报 timed_out（阻塞版、事件版）" {
    try limited(blocking());
    var ev = try Evented.init(testing.allocator(), .{});
    defer ev.deinit();
    try ev.run(limited, .{ev.io()});
}

fn send_late(s: Socket) void {
    thread.sleep(.from_ms(20));
    _ = send_sync(s, "late") catch 0;
}

fn drain(s: Socket, want: usize) void {
    thread.sleep(.from_ms(20));
    var buf: [65536]u8 = undefined;
    var got: usize = 0;
    while (got < want) {
        const n = recv_sync(s, &buf) catch return;
        if (n == 0) return;
        got += n;
    }
}

test "组播：加入了的都收得到（两个绑同一个端口），离开了就收不到；不是组播的地址说得清" {
    if (builtin.os not in .{ .windows, .linux, .macos }) return;
    const io = blocking();
    const here = Address.localhost(0);
    // 只在本机转：Windows 上绑回环的地址，别的系统绑它收不到组播
    const from = try UdpSocket.bind(io, here);
    defer from.close(io);
    const first = try UdpSocket.bind_shared(io, if (builtin.os == .windows) here else Address.any(0));
    defer first.close(io);
    const port = try first.port();
    const second = try UdpSocket.bind_shared(
        io, if (builtin.os == .windows) Address.localhost(port) else Address.any(port)
    );
    defer second.close(io);
    const group = Address.ip4(239, 77, 77, 77, port);
    try first.join(group, here);
    try second.join(group, here);
    try from.multicast(.{ .on = here });
    _ = try from.send_to(io, "anyone there?", group);
    var buf: [64]u8 = undefined;
    for s in [_]UdpSocket{ first, second } {
        const got = try s.recv_from_within(io, &buf, .from_secs(5));
        try #expect(buf[0..got.len] == "anyone there?" and got.from.port == try from.port());
    }
    try second.leave(group, here);
    _ = try from.send_to(io, "still?", group);
    try #expect((try first.recv_from_within(io, &buf, .from_secs(5))).len == 6);
    try #expect_error(error.timed_out, second.recv_from_within(io, &buf, .from_ms(60)));
    try #expect_error(error.not_multicast, first.join(Address.localhost(port)));
    try from.allow_broadcast();
    try #expect(Address.broadcast(9).is_multicast() == false and group.is_multicast());
}

test "连上的是自己：两头一个地址，认得出来；平常的连接不算" {
    const l = try tcp_listen_sync(Address.localhost(0));
    defer close_sock(l);
    const s = try tcp_connect_sync(Address.localhost(try local_port(l)));
    defer close_sock(s);
    try #expect(!itself(.{ .sock = s }));
    // 先绑好再连自己绑的那个：同时打开，每次都连上自己
    const me = try new_socket(false);
    defer close_sock(me);
    var at = to_sockaddr(Address.localhost(0));
    try #expect(sock_bind(me, &at.bytes, at.len) == 0);
    at = to_sockaddr(Address.localhost(try local_port(me)));
    if (sock_connect(me, &at.bytes, at.len) == 0) (try #expect(itself(.{ .sock = me })));
}

test "设成了不等的套接字，阻塞版照样等：收的等到有，发的等到放得下" {
    const l = try tcp_listen_sync(Address.localhost(0));
    defer close_sock(l);
    const s = try tcp_connect_sync(Address.localhost(try local_port(l)));
    defer close_sock(s);
    const peer = try tcp_accept_sync(l);
    defer close_sock(peer);
    sock_set_nonblock(s, true);
    sock_set_nonblock(peer, true);
    var t = try thread.spawn(testing.allocator(), .{}, send_late, .{s});
    var buf: [8]u8 = undefined;
    const n = try recv_sync(peer, &buf);
    t.join();
    try #expect(buf[0..n] == "late");
    const all: usize = 32 << 20; // 比两头的缓冲都大
    t = try thread.spawn(testing.allocator(), .{}, drain, .{ peer, all });
    const chunk = #splat([65536]u8, 7);
    var sent: usize = 0;
    while (sent < all) sent += try send_sync(s, chunk[0..#min(all - sent, chunk.len)]);
    t.join();
}

test fn whole(io: Io) !void {
    const l = try TcpListener.listen(io, Address.localhost(0));
    defer l.close(io);
    const at = try l.local();
    try #expect(!at.v6 and at.port == try l.port());
    var seen: u32 = 0;
    var g = Group.init(io, testing.allocator());
    defer g.deinit();
    try g.spawn(|| => { // 一直接的循环：不返回，取消了才完
        while (true) {
            const s = try l.accept(io);
            defer s.close(io);
            for piece in [_][]const u8{ "\x03a", "b", "cx" } { try s.write_all(io, piece); }
            seen += 1;
        }
    }, .{});
    const s = try TcpStream.connect(io, at);
    defer s.close(io);
    var n: [1]u8 = undefined;
    var body: [8]u8 = undefined;
    try s.read_exact(io, &n);
    try s.read_exact(io, body[0 .. n[0] as usize]);
    try #expect(body[0..3] == "abc" and seen == 1);
    try #expect_error(error.end_of_stream, s.read_exact(io, body[0..4]));
}

test "读满：一段段零碎来的凑齐，不够就断了的说；监听的地址；组里起不返回的循环" {
    var ev = try Evented.init(testing.allocator(), .{});
    defer ev.deinit();
    try ev.run(whole, .{ev.io()});
}
