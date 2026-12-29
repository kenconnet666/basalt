//! 套接字：一个函数一个系统调用。getaddrinfo 认数字地址、localhost、/etc/hosts，别的查 DNS（/etc/resolv.conf 的 nameserver，
//! UDP 的 A / AAAA 查询：同 musl 的 res_query 那一路的最小做法；不认 search、options）；结果一项一块（addrinfo 后面紧跟着地址），
//! freeaddrinfo 一块块放。

import .sys.{call, call6, int, s, p};
import .abi;
import .file.{open, close, read, poll};
import .time.{clock_gettime};
import .mem.{malloc, free};

export fn socket(af: i32, kind: i32, proto: i32) i32 {
    return int(call(.socket, s(af), s(kind), s(proto)));
}

export fn socketpair(domain: i32, kind: i32, protocol: i32, pair: *[2]i32) i32 {
    return int(call6(.socketpair, s(domain), s(kind), s(protocol), #int_from_ptr(pair), 0, 0));
}

export fn bind(fd: i32, addr: *const anyopaque, len: u32) i32 {
    return int(call(.bind, s(fd), #int_from_ptr(addr), len));
}

export fn connect(fd: i32, addr: *const anyopaque, len: u32) i32 {
    return int(call(.connect, s(fd), #int_from_ptr(addr), len));
}

export fn listen(fd: i32, backlog: i32) i32 {
    return int(call(.listen, s(fd), s(backlog), 0));
}

export fn accept4(fd: i32, addr: ?*anyopaque, len: ?*anyopaque, flags: i32) i32 {
    return int(call6(.accept4, s(fd), p(addr), p(len), s(flags), 0, 0));
}

export fn accept(fd: i32, addr: ?*anyopaque, len: ?*anyopaque) i32 {
    return int(call6(.accept4, s(fd), p(addr), p(len), 0, 0, 0)); // accept 在 s390x 上没有
}

export fn getsockname(fd: i32, addr: *anyopaque, len: *u32) i32 {
    return int(call(.getsockname, s(fd), #int_from_ptr(addr), #int_from_ptr(len)));
}

export fn getpeername(fd: i32, addr: *anyopaque, len: *u32) i32 {
    return int(call(.getpeername, s(fd), #int_from_ptr(addr), #int_from_ptr(len)));
}

export fn getsockopt(fd: i32, level: i32, name: i32, val: *anyopaque, len: *u32) i32 {
    return int(call6(.getsockopt, s(fd), s(level), s(name), #int_from_ptr(val), #int_from_ptr(len), 0));
}

export fn setsockopt(fd: i32, level: i32, name: i32, val: *const anyopaque, len: u32) i32 {
    return int(call6(.setsockopt, s(fd), s(level), s(name), #int_from_ptr(val), len, 0));
}

export fn shutdown(fd: i32, how: i32) i32 {
    return int(call(.shutdown, s(fd), s(how), 0));
}

export fn sendto(fd: i32, buf: [*]const u8, len: usize, flags: i32, to: ?*const anyopaque, tolen: u32) isize {
    return call6(.sendto, s(fd), #int_from_ptr(buf), len, s(flags), p(to), tolen);
}

export fn send(fd: i32, buf: [*]const u8, len: usize, flags: i32) isize {
    return sendto(fd, buf, len, flags, null, 0);
}

export fn recvfrom(fd: i32, buf: [*]u8, len: usize, flags: i32, from: ?*anyopaque, fromlen: ?*anyopaque) isize {
    return call6(.recvfrom, s(fd), #int_from_ptr(buf), len, s(flags), p(from), p(fromlen));
}

export fn recv(fd: i32, buf: [*]u8, len: usize, flags: i32) isize {
    return recvfrom(fd, buf, len, flags, null, null);
}

// ---------------------------------------------------------------- getaddrinfo

const AddrInfo = struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: u32,
    addr: ?*[28]u8,
    canonname: ?[*]u8,
    next: ?*AddrInfo
};
const af_inet: i32 = 2;
const af_inet6: i32 = 10;
const eai_noname: i32 = -2;
const eai_memory: i32 = -10;
const eai_family: i32 = -6;

const Address = struct { family: i32, bytes: [16]u8 };

fn parse_v4(text: []const u8, out: *[16]u8) bool {
    var part: u32 = 0;
    var parts: usize = 0;
    var digits: usize = 0;
    for c in text {
        if (c == '.') {
            if (digits == 0 or parts == 3) return false;
            out[parts] = #trunc(u8, part);
            parts += 1;
            part = 0;
            digits = 0;
        } else if (c >= '0' and c <= '9') {
            part = part * 10 + (c - '0') as u32;
            digits += 1;
            if (part > 255 or digits > 3) return false;
        } else {
            return false;
        }
    }
    if (digits == 0 or parts != 3) return false;
    out[3] = #trunc(u8, part);
    return true;
}

fn hex(c: u8) ?u32 {
    if (c >= '0' and c <= '9') return (c - '0') as u32;
    if (c >= 'a' and c <= 'f') return (c - 'a' + 10) as u32;
    if (c >= 'A' and c <= 'F') return (c - 'A' + 10) as u32;
    return null;
}

// 八组十六进制、可以有一个 :: 省掉中间的零（末尾带 IPv4 的写法不认）
fn parse_v6(text: []const u8, out: *[16]u8) bool {
    var groups: [8]u16 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var n: usize = 0;
    var gap: ?usize = null;
    var i: usize = 0;
    if (text.len >= 2 and text[0] == ':' and text[1] == ':') {
        gap = 0;
        i = 2;
    }
    while (i < text.len) {
        var v: u32 = 0;
        var digits: usize = 0;
        while (i < text.len and text[i] != ':') : (i += 1) {
            v = v * 16 + (hex(text[i]) ?? return false);
            digits += 1;
            if (digits > 4) return false;
        }
        if (digits == 0 or n == 8) return false;
        groups[n] = #trunc(u16, v);
        n += 1;
        if (i == text.len) break;
        i += 1; // ':'
        if (i < text.len and text[i] == ':') {
            if (gap != null) return false;
            gap = n;
            i += 1;
        } else if (i == text.len) {
            return false;
        }
    }
    if (gap) |g| {
        if (n == 8) return false;
        const tail = n - g;
        var k: usize = 0;
        while (k < tail) : (k += 1) {
            groups[7 - k] = groups[n - 1 - k];
            groups[n - 1 - k] = 0;
        }
        for j in [g .. (8 - tail)) { groups[j] = 0; }
    } else if (n != 8) {
        return false;
    }
    for j in [0..8) {
        out[2 * j] = #trunc(u8, groups[j] >> 8);
        out[2 * j + 1] = #trunc(u8, groups[j]);
    }
    return true;
}

fn parse(text: []const u8) ?Address {
    var a = Address{ .family = af_inet, .bytes = undefined };
    for i in [0..16) { a.bytes[i] = 0; }
    if (parse_v4(text, &a.bytes)) return a;
    a.family = af_inet6;
    if (parse_v6(text, &a.bytes)) return a;
    return null;
}

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for x, i in a, [0..) {
        const y = b[i];
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

fn space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

// 读一个小的配置文件（/etc/hosts、/etc/resolv.conf）到 buf：读到的长度（打不开是 0）
fn slurp(path: [*:0]const u8, buf: []u8) usize {
    const fd = open(path, 0x80000, 0);
    if (fd < 0) return 0;
    defer _ = close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const r = read(fd, buf.ptr + len, buf.len - len);
        if (r <= 0) break;
        len += r as usize;
    }
    return len;
}

// 一行切成词（# 以后是注释）；词的个数
fn words_of(line0: []const u8, words: *[16][]const u8) usize {
    var line = line0;
    for c, i in line, [0..) {
        if (c == '#' or c == ';') {
            line = line[0..i];
            break;
        }
    }
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len and count < words.len) {
        while (i < line.len and space(line[i])) i += 1;
        const start = i;
        while (i < line.len and !space(line[i])) i += 1;
        if (i > start) {
            words[count] = line[start..i];
            count += 1;
        }
    }
    return count;
}

// /etc/hosts 里找名字：每行“地址 名字 别名……”
fn from_hosts(name: []const u8, family: i32, out: *[4]Address) usize {
    var buf: [16384]u8 = undefined;
    const len = slurp("/etc/hosts", &buf);
    var found: usize = 0;
    var at: usize = 0;
    while (at < len and found < out.len) {
        var end = at;
        while (end < len and buf[end] != '\n') end += 1;
        const line = buf[at..end];
        at = end + 1;
        var words: [16][]const u8 = undefined;
        const count = words_of(line, &words);
        if (count < 2) continue;
        const addr = parse(words[0]) ?? continue;
        if (family != 0 and addr.family != family) continue;
        for w in words[1..count] {
            if (same(w, name)) {
                out[found] = addr;
                found += 1;
                break;
            }
        }
    }
    return found;
}

// ---------------------------------------------------------------- DNS

const PollFd = struct { fd: i32, events: i16, revents: i16 = 0 };

// /etc/resolv.conf 的 nameserver（最多 3 个，同 glibc 的 MAXNS）；一个都没有时问 127.0.0.1（同 glibc）
fn nameservers(out: *[3]Address) usize {
    var buf: [8192]u8 = undefined;
    const len = slurp("/etc/resolv.conf", &buf);
    var n: usize = 0;
    var at: usize = 0;
    while (at < len and n < out.len) {
        var end = at;
        while (end < len and buf[end] != '\n') end += 1;
        const line = buf[at..end];
        at = end + 1;
        var words: [16][]const u8 = undefined;
        if (words_of(line, &words) < 2 or !same(words[0], "nameserver")) continue;
        var text = words[1];
        for c, i in text, [0..) { // fe80::1%eth0：不认作用域
            if (c == '%') {
                text = text[0..i];
                break;
            }
        }
        if (parse(text)) |a| {
            out[n] = a;
            n += 1;
        }
    }
    if (n == 0) {
        out[0] = .{ .family = af_inet, .bytes = .{ 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
        n = 1;
    }
    return n;
}

const qtype_a: u16 = 1;
const qtype_aaaa: u16 = 28;

// name 的 A（family 是 0 或 IPv4 时）、AAAA（0 或 IPv6 时）记录：每个 nameserver 轮着问，两轮
fn from_dns(name: []const u8, family: i32, out: *[4]Address) usize {
    var servers: [3]Address = undefined;
    const ns = nameservers(&servers);
    var found: usize = 0;
    for qtype in ([_]u16{ qtype_a, qtype_aaaa }) {
        if ((qtype == qtype_a and family == af_inet6) or (qtype == qtype_aaaa and family == af_inet)) continue;
        var answered = false;
        for _ in [0..2) {
            for server in servers[0..ns] {
                if (query(server, name, qtype, out, &found)) {
                    answered = true;
                    break;
                }
            }
            if (answered) break;
        }
    }
    return found;
}

// 问一次：有回答（包括“没有这个名字”、没有这类记录）是 true；超时、服务器出错（SERVFAIL 这些）是 false，换下一个问
fn query(server: Address, name: []const u8, qtype: u16, out: *[4]Address, found: *usize) bool {
    var msg: [512]u8 = undefined;
    var ts = [2]i64{ 0, 0 };
    _ = clock_gettime(1, &ts);
    const id = #trunc(u16, (ts[1] as u64) ^ ((ts[1] as u64) >> 16));
    const head = [_]u8{ #trunc(u8, id >> 8), #trunc(u8, id), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0 }; // 要递归、一个问题
    for b, i in head, [0..) { msg[i] = b; }
    var at: usize = 12;
    // 名字：一段段（长度 + 字节），0 结尾；末尾的点去掉
    var n = name;
    if (n.len != 0 and n[n.len - 1] == '.') n = n[0 .. n.len - 1];
    if (n.len == 0 or n.len > 253) return true;
    var start: usize = 0;
    for i in [0 .. n.len + 1) {
        if (i < n.len and n[i] != '.') continue;
        const label = n[start..i];
        if (label.len == 0 or label.len > 63) return true; // 名字不对：当成查不到
        msg[at] = label.len as u8;
        for c, k in label, [0..) { msg[at + 1 + k] = c; }
        at += 1 + label.len;
        start = i + 1;
    }
    const tail = [_]u8{ 0, #trunc(u8, qtype >> 8), #trunc(u8, qtype), 0, 1 }; // 根、类型、IN
    for b, i in tail, [0..) { msg[at + i] = b; }
    at += tail.len;
    // 发、等两秒、收
    const fd = socket(server.family, #trunc(i32, abi.sock_dgram) | 0x80000, 0); // SOCK_CLOEXEC
    if (fd < 0) return false;
    defer _ = close(fd);
    var sa: [28]u8 = undefined;
    const sa_len = sockaddr(&sa, server, 53);
    if (connect(fd, &sa, sa_len) < 0 or send(fd, &msg, at, 0) != at as isize) return false;
    var pfd = PollFd{ .fd, .events = 1 }; // POLLIN
    if (poll(&pfd, 1, 2000) <= 0) return false;
    var resp: [1500]u8 = undefined;
    const got = recv(fd, &resp, resp.len, 0);
    if (got < 12) return false;
    const r = resp[0 .. (got as usize)];
    if (r[0] != head[0] or r[1] != head[1] or r[2] & 0x80 == 0) return false; // 不是这次的回答
    const rcode = r[3] & 0x0f;
    if (rcode == 3) return true; // 没有这个名字
    if (rcode != 0) return false;
    const qd = (r[4] as usize) << 8 | r[5];
    const an = (r[6] as usize) << 8 | r[7];
    var pos: usize = 12;
    for _ in [0..qd) { pos = (skip_name(r, pos) ?? return true) + 4; }
    for _ in [0..an) {
        pos = skip_name(r, pos) ?? return true;
        if (pos + 10 > r.len) return true;
        const kind = (r[pos] as u16) << 8 | r[pos + 1];
        const class = (r[pos + 2] as u16) << 8 | r[pos + 3];
        const rdlen = (r[pos + 8] as usize) << 8 | r[pos + 9];
        pos += 10;
        if (pos + rdlen > r.len) return true;
        const want: usize = if (qtype == qtype_a) 4 else 16;
        if (kind == qtype and class == 1 and rdlen == want and found.* < out.len) { // CNAME 这些跳过：同一个回答里跟着的是它指向的 A / AAAA
            var a = Address{ .family = if (qtype == qtype_a) af_inet else af_inet6, .bytes = undefined };
            for i in [0..16) { a.bytes[i] = if (i < rdlen) r[pos + i] else 0; }
            out[found.*] = a;
            found.* += 1;
        }
        pos += rdlen;
    }
    return true;
}

// 跳过回答里的一个名字（一段段的，或者压缩：两个字节的指针结尾）
fn skip_name(r: []const u8, at0: usize) ?usize {
    var at = at0;
    while (at < r.len) {
        const len = r[at];
        if (len == 0) return at + 1;
        if (len & 0xc0 == 0xc0) return if (at + 2 <= r.len) at + 2 else null;
        at += 1 + len as usize;
    }
    return null;
}

// 地址 + 端口写成 sockaddr_in / sockaddr_in6：给的长度
fn sockaddr(sa: *[28]u8, a: Address, port: u16) u32 {
    for i in [0..28) { sa[i] = 0; }
    #ptr_from_int(*u16, #int_from_ptr(sa)).* = #trunc(u16, a.family as u32); // sa_family：本机字节序（s390x 是大端）
    sa[2] = #trunc(u8, port >> 8); // 端口是网络字节序
    sa[3] = #trunc(u8, port);
    if (a.family == af_inet) {
        for i in [0..4) { sa[4 + i] = a.bytes[i]; }
        return 16;
    }
    for i in [0..16) { sa[8 + i] = a.bytes[i]; }
    return 28;
}

export fn getaddrinfo(node: ?[*:0]const u8, service: ?[*:0]const u8, hints: ?*const AddrInfo, res: *?*AddrInfo) i32 {
    const family = if (hints) |h| h.family else 0;
    if (family != 0 and family != af_inet and family != af_inet6) return eai_family;
    var port: u16 = 0;
    if (service) |sv| {
        var i: usize = 0;
        while (sv[i] != 0) : (i += 1) {
            if (sv[i] < '0' or sv[i] > '9') return eai_noname; // 服务名（http 这些）不认
            port = port *% 10 +% (sv[i] - '0') as u16;
        }
    }
    var addrs: [4]Address = undefined;
    var count: usize = 0;
    const n = node ?? return eai_noname;
    var len: usize = 0;
    while (n[len] != 0) len += 1;
    const name = n[0..len];
    if (parse(name)) |a| {
        if (family == 0 or a.family == family) {
            addrs[0] = a;
            count = 1;
        }
    } else {
        count = from_hosts(name, family, &addrs);
        if (count == 0 and !same(name, "localhost")) count = from_dns(name, family, &addrs);
        if (count == 0 and same(name, "localhost")) {
            if (family != af_inet6) {
                addrs[count] = .{ .family = af_inet, .bytes = .{ 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
                count += 1;
            }
            if (family != af_inet) {
                addrs[count] = .{ .family = af_inet6, .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } };
                count += 1;
            }
        }
    }
    if (count == 0) return eai_noname;
    var head: ?*AddrInfo = null;
    var tail: ?*AddrInfo = null;
    for a in addrs[0..count] {
        const block = malloc(#size_of(AddrInfo) + 28) ?? {
            freeaddrinfo(head);
            return eai_memory;
        };
        const info = #ptr_from_int(*AddrInfo, #int_from_ptr(block));
        const sa = #ptr_from_int(*[28]u8, #int_from_ptr(block) + #size_of(AddrInfo));
        _ = sockaddr(sa, a, port);
        info.* = .{
            .flags = 0,
            .family = a.family,
            .socktype = if (hints) |h| h.socktype else 0,
            .protocol = if (hints) |h| h.protocol else 0,
            .addrlen = if (a.family == af_inet) 16 else 28,
            .addr = sa,
            .canonname = null,
            .next = null,
        };
        if (tail) |t| t.next = info else head = info;
        tail = info;
    }
    res.* = head;
    return 0;
}

export fn freeaddrinfo(res: ?*AddrInfo) void {
    var at = res;
    while (at) |info| {
        at = info.next;
        free(#ptr_from_int([*]u8, #int_from_ptr(info)));
    }
}
