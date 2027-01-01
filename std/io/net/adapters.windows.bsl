// 这台机器的网卡（links.bsl 用）：iphlpapi.dll 的 GetAdaptersAddresses。用到时才载它，不用网卡的程序不跟着带一个 DLL
import std.core.collections.{List};
import std.core.mem;
import std.core.text;
import std.sys.{Library};

pub fn list_links(a: mem.Allocator, out: *List(OwnAddress)) void {
    var lib = Library.open("iphlpapi.dll") catch return;
    defer lib.deinit();
    const ask = lib.symbol(*fn (u32, u32, ?*anyopaque, ?*Adapter, *u32) u32, "GetAdaptersAddresses") ?? return;
    var size: u32 = 32 << 10;
    var words: []u64 = &.{};
    for _ in [0..4) { // 要多大它说了算；问和拿之间多了一块网卡就再来一次
        words = mem.alloc(a, u64, (size / 8 + 1) as usize);
        const r = ask(0, 0x8e, null, words.ptr as *Adapter, &size); // 不要任播、组播、DNS，要网关
        if (r == 0) break;
        if (r != 111) return; // ERROR_BUFFER_OVERFLOW
        words = &.{};
    }
    if (words.len == 0) return;
    var at: ?*Adapter = words.ptr as *Adapter;
    while (at) |x| {
        at = x.next;
        if (x.status != 1 or x.kind == 24) continue; // 没接上的、回环
        const name = text.from_utf16(a, utf16_z(x.friendly));
        const about = text.from_utf16(a, utf16_z(x.description));
        const kind = kind_by_name(about) ?? kind_by_name(name) ?? kind_of(x.kind);
        var gateway = false;
        var g = x.gateways;
        while (g) |y| : (g = y.next) {
            const to = from_sockaddr(y.at, 0) ?? continue;
            gateway = gateway or !to.ip[0..].all(|b| => b == 0);
        }
        var u = x.addresses;
        while (u) |y| {
            u = y.next;
            out.push(.{ .name, .at = from_sockaddr(y.at, 0) ?? continue, .kind, .gateway });
        }
    }
}

// IF_TYPE_…：53 是纯软件的（wintun、代理），131 是隧道，23 是 PPP
fn kind_of(n: u32) LinkKind {
    return switch (n) { 6 => .wired, 71 => .wireless, 53, 131, 23 => .tunnel, else => .other };
}

fn utf16_z(p: [*:0]const u16) []const u16 {
    var n: usize = 0;
    while (p[n] != 0) n += 1;
    return p[0..n];
}

// IP_ADAPTER_ADDRESSES_LH，到网关为止
const Adapter = struct {
    length: u32, index: u32, next: ?*Adapter, id: *anyopaque,
    addresses: ?*Listed, anycast: ?*anyopaque, multicast: ?*anyopaque, dns: ?*anyopaque,
    suffix: ?*anyopaque, description: [*:0]const u16, friendly: [*:0]const u16,
    physical: [8]u8, physical_len: u32, flags: u32, mtu: u32, kind: u32, status: u32, index6: u32, zones: [16]u32,
    prefix: ?*anyopaque, send_speed: u64, receive_speed: u64, wins: ?*anyopaque, gateways: ?*Listed
};

// IP_ADAPTER_UNICAST_ADDRESS、IP_ADAPTER_GATEWAY_ADDRESS 开头一样的那段
const Listed = struct { length: u32, flags: u32, next: ?*Listed, at: ?*const [28]u8, at_len: i32 };
