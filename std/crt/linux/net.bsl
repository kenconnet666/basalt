//! 套接字：一个函数一个系统调用。getaddrinfo 认数字地址、localhost 和 /etc/hosts（DNS 查询还没做：查不到报 EAI_NONAME，
//! plan.md 记着）；结果一项一块（addrinfo 后面紧跟着地址），freeaddrinfo 一块块放。

import .sys.{call, call6, int, s, p};
import .file.{open, close, read};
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

export fn setsockopt(fd: i32, level: i32, name: i32, val: *const anyopaque, len: u32) i32 {
    return int(call6(.setsockopt, s(fd), s(level), s(name), #int_from_ptr(val), len, 0));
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

const AddrInfo = struct { flags: i32, family: i32, socktype: i32, protocol: i32, addrlen: u32, addr: ?*[28]u8, canonname: ?[*]u8, next: ?*AddrInfo };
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

// /etc/hosts 里找名字：每行“地址 名字 别名……”，# 以后是注释
fn from_hosts(name: []const u8, family: i32, out: *[4]Address) usize {
    const fd = open("/etc/hosts", 0x80000, 0);
    if (fd < 0) return 0;
    defer _ = close(fd);
    var buf: [16384]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const r = read(fd, #ptr_from_int([*]u8, #int_from_ptr(&buf) + len), buf.len - len);
        if (r <= 0) break;
        len += r as usize;
    }
    var found: usize = 0;
    var at: usize = 0;
    while (at < len and found < out.len) {
        var end = at;
        while (end < len and buf[end] != '\n') end += 1;
        var line = buf[at..end];
        at = end + 1;
        for c, i in line, [0..) {
            if (c == '#') {
                line = line[0..i];
                break;
            }
        }
        var words: [16][]const u8 = undefined;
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
        for i in [0..28) { sa[i] = 0; }
        sa[0] = #trunc(u8, a.family as u32); // sa_family（小端的 u16）
        sa[2] = #trunc(u8, port >> 8); // 端口是网络字节序
        sa[3] = #trunc(u8, port);
        if (a.family == af_inet) {
            for i in [0..4) { sa[4 + i] = a.bytes[i]; }
        } else {
            for i in [0..16) { sa[8 + i] = a.bytes[i]; }
        }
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
