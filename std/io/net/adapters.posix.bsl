// 这台机器的网卡（links.bsl 用），一个地址一项，同一块网卡出现几次。macOS 用 getifaddrs；Linux、安卓的 IPv4 问内核
// （SIOCGIFCONF），IPv6 读 /proc/net/if_inet6：静态链的程序用自己写的 C 库（std/crt），安卓 7 以前也没有 getifaddrs
import builtin;
import std.core.collections.{List};
import std.core.c;
import std.core.hex;
import std.core.mem;
import ..fs.{blocking};
import ..fs;

pub fn list_links(a: mem.Allocator, out: *List(OwnAddress)) void {
    if (builtin.os == .macos) list_all(a, out);
    if (builtin.os == .linux or builtin.os == .android) { list_v4(a, out); list_v6(a, out); }
}

fn list_all(a: mem.Allocator, out: *List(OwnAddress)) void {
    var all: ?*Listed = null;
    if (getifaddrs(&all) != 0) return;
    defer freeifaddrs(all);
    const routed = routed_address();
    var at = all;
    while (at) |x| {
        at = x.next;
        const own = from_sockaddr(x.at, 0) ?? continue; // 别的地址族（网卡自己的硬件地址）
        put(a, out, c.span(x.name), x.flags, own, routed);
    }
}

fn put(a: mem.Allocator, out: *List(OwnAddress), name: []const u8, flags: u32, at: Address, routed: ?Address) void {
    if (flags & 0x1 == 0 or flags & 0x8 != 0) return; // 没开着的、回环（IFF_UP、IFF_LOOPBACK）
    const kind = kind_by_name(name) ?? kind_of(name, flags & 0x10 != 0);
    out.push(.{ .name = mem.dupe(a, u8, name), .at, .kind, .gateway = routed != null and routed == at });
}

// 内核的 struct ifreq：名字 16 个字节，后面一个联合（64 位的系统上 24 个字节，32 位的 16 个）
const Request = struct { name: [16]u8, v: [if (#size_of(usize) == 8) 24 else 16]u8 };
const Ask = struct { size: i32, all: *anyopaque }; // struct ifconf

fn list_v4(a: mem.Allocator, out: *List(OwnAddress)) void {
    const s = new_socket_af(ip_family(false), sock_dgram, 17) catch return;
    defer close_sock(s);
    const routed = routed_address();
    var all: [128]Request = #zero([128]Request);
    var ask = Ask{ .size = #size_of([128]Request) as i32, .all = &all };
    if (ioctl(s.handle as i32, 0x8912, &ask) != 0) return; // SIOCGIFCONF
    for *x in all[0 .. ask.size as usize / #size_of(Request)] {
        var at: [28]u8 = #zero([28]u8);
        mem.copy(at[0..16], x.v[0..16]);
        const own = from_sockaddr(&at, 0) ?? continue;
        var q = Request{ .name = x.name, .v = undefined };
        if (ioctl(s.handle as i32, 0x8913, &q) != 0) continue; // SIOCGIFFLAGS
        put(a, out, name_of(&x.name), mem.read(u16, q.v[0..], mem.native), own, routed);
    }
}

fn name_of(raw: *const [16]u8) []const u8 { return raw[0 .. raw[0..].index_of_byte(0) ?? raw.len]; }

// 一行一个：三十二个十六进制的数、第几块网卡、前缀多长、范围、标志、网卡的名字
fn list_v6(a: mem.Allocator, out: *List(OwnAddress)) void {
    const text = fs.read_file(blocking(), a, "/proc/net/if_inet6") catch return;
    for line in text.lines() {
        var words = line.split_any(" ");
        const raw = words.next() ?? continue;
        var at = Address.any(0);
        at.v6 = true;
        if (raw.len != 32) continue;
        _ = hex.decode(&at.ip, raw) catch continue;
        const name = line.trim_end().after_last(" ");
        put(a, out, name, if (name == "lo") 0x9 else 0x1, at, null);
    }
}

// 网卡名字的开头：en / eth 是有线的（macOS 上 en0 常常是 Wi-Fi，分不出来，也不要紧），wl 是无线的
fn kind_of(name: []const u8, point_to_point: bool) LinkKind {
    for w in [_][]const u8{ "tun", "tap", "utun", "wg", "zt", "ppp", "ipsec" } {
        if (name.starts_with(w)) return .tunnel;
    }
    for w in [_][]const u8{ "br-", "veth", "bridge", "vnic", "lxc", "cni" } {
        if (name.starts_with(w)) return .virtual;
    }
    if (point_to_point) return .tunnel; // IFF_POINTOPOINT
    if (name.starts_with("wl")) return .wireless;
    return if (name.starts_with("en") or name.starts_with("eth")) .wired else .other;
}

// 系统往外发会用的那个地址：它那块网卡有网关。只是问一下怎么走，什么也没有发出去
fn routed_address() ?Address {
    const s = new_socket_af(ip_family(false), sock_dgram, 17) catch return null;
    defer close_sock(s);
    var sa = to_sockaddr(Address.ip4(192, 0, 2, 1, 9)); // 192.0.2.0/24 是写文档用的，谁也不是（RFC 5737）
    if (sock_connect(s, &sa.bytes, sa.len) != 0) return null;
    return (end_of(s, false) catch return null).host();
}

const Listed = struct {
    next: ?*Listed, name: [*:0]const u8, flags: u32, at: ?*const [28]u8, mask: ?*anyopaque, other: ?*anyopaque,
    data: ?*anyopaque
};
extern fn ioctl(fd: i32, request: usize, ...) i32;
extern fn getifaddrs(out: *?*Listed) i32;
extern fn freeifaddrs(list: ?*Listed) void;
