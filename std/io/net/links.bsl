//*
这台机器有哪些网卡、各是什么地址（adapters.windows.bsl：GetAdaptersAddresses；adapters.posix.bsl：getifaddrs）。

    for x in io.own_addresses(a) { io.println($"{x.name}: {x.at}"); }     // 局域网里别人最可能连得上的排在前面
    const at = io.own_address() ?? …;                                     // 就是头一个

代理软件、VPN 开着时，系统往外发走的是它的隧道，那个地址同一个局域网里的手机连不上：所以不能只问“往外发用哪个”，要看网卡是
什么（2026-12-31 的写法就是那样问的，这台机器上给出的是代理的 172.18.0.1）。
*//
import std.core.collections.{List};
import std.core.io;
import std.core.mem;
import std.core.testing;

/// wired、wireless 是真的网卡；virtual 是虚拟机、容器用的，tunnel 是 VPN、代理的：别的机器多半连不到这两种
pub const LinkKind = enum { wired, wireless, other, virtual, tunnel };

pub const OwnAddress = struct {
    name: []const u8, // 网卡的名字：“以太网”、“WLAN”、wlan0
    at: Address, // 端口是 0
    kind: LinkKind,
    gateway: bool = false, // 有网关：真接着一个网（虚拟机的网卡一般没有）

    pub fn format(self: *const OwnAddress, w: io.Writer) !void { try w.print($"{self.at} ({self.name})"); }

    // 越小越先：真网卡、有网关、IPv4
    fn rank(self: *const OwnAddress) u32 {
        const real = self.kind == .wired or self.kind == .wireless;
        return (if (real) 0 else 1 + self.kind as u32) * 4 + (if (self.gateway) 0 else 2) + (if (self.at.v6) 1 else 0);
    }
};

/// 这台机器自己的地址，局域网里别人最可能连得上的排在前面；回环的、只在一根线上有用的（fe80::…）不给。名字也从 a 分配
@also_called(
    "network_interfaces", "interfaces", "if_addrs", "get_if_addrs", "net_if_addrs", "interface_addresses", "adapters",
    "list_afinet_netifas"
)
pub fn own_addresses(@arena a: mem.Allocator) []OwnAddress {
    var out = List(OwnAddress).init(a);
    list_links(a, &out);
    out.retain(|x| => !(x.at.v6 and x.at.ip[0] == 0xfe and x.at.ip[1] & 0xc0 == 0x80) and !is_loopback(&x.at));
    out.items.sort_by_key(|x| => x.rank());
    return out.items;
}

/// 告诉同一个局域网里的手机、别的电脑连哪里：真网卡上的那个地址（端口是 0）。没联网是 null。有好几个能选的用 own_addresses
@also_called("local_ip", "my_ip", "lan_address", "get_local_ip", "host_address", "outbound_address")
pub fn own_address() ?Address {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const all = own_addresses(arena.allocator());
    return if (all.len == 0) null else all[0].at;
}

fn is_loopback(x: *const Address) bool {
    if (!x.v6) return x.ip[0] == 127;
    return x.ip == (Address.parse("::1") ?? return false).ip;
}

// 照网卡的名字、说明认：虚拟机、容器的，VPN、代理的。别的不知道
pub fn kind_by_name(s: []const u8) ?LinkKind {
    const has: Fn([]const u8) bool = |w| => s.contains_ignore_case(w);
    for w in [_][]const u8{ "hyper-v", "virtualbox", "vmware", "vethernet", "docker", "virbr", "vmnet", "parallels" } {
        if (has(w)) return .virtual;
    }
    for w in [_][]const u8{ "tap-", "wintun", "wireguard", "tailscale", "zerotier", "openvpn", "vpn", "tunnel" } {
        if (has(w)) return .tunnel;
    }
    return null;
}

test "认网卡的名字" {
    try #expect(kind_by_name("Hyper-V Virtual Ethernet Adapter") == .virtual and kind_by_name("docker0") == .virtual);
    try #expect(kind_by_name("TAP-Windows Adapter V9") == .tunnel
        and kind_by_name("Intel(R) Ethernet Connection") == null);
}

test "自己在局域网里的地址：有就不是回环的，头一个绑得上" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const all = own_addresses(arena.allocator());
    for *x in all { try #expect(x.at.port == 0 and !is_loopback(&x.at) and x.name.len != 0); }
    const own = own_address() ?? return; // 没联网的机器
    try #expect(own == all[0].at);
    close_sock(try udp_bind_sync(own));
}
