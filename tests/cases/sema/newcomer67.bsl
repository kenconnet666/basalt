// 照 Zig、Go 的直觉写一个 DNS 转发服务器：开放的枚举、按字节读写、注释去掉一截、可空的枚举问 is、循环里起协程抓了两个变量
import std.core.mem;
import std.heap;
import std.io;

const Kind = enum(u16) { a = 1, mx = 15, _ }; // #error(P001): goes through 'num.checked_cast(n, Kind)'

const Code = enum { ok, refused };

fn answer(from: io.Address, name: []const u8, data: []const u8) void {
    _ = .{ from, name, data };
}

pub fn main() !void {
    const a = heap.gpa();
    const sys = io.blocking();
    const sock = try io.UdpSocket.bind(sys, io.Address.localhost(0));
    defer sock.close(sys);
    var g = io.Group.init(sys, a);
    defer g.deinit();
    var buf: [512]u8 = undefined;
    const code: ?Code = null;
    if (code is .ok) return; // #error(S002): 'is' needs a union, found ?Code (compare with '==')
    mem.write_int(u16, buf[0..2], 1, .big); // #error(S012): written with 'mem.set_int_at(u16, bytes, offset, x, .little)'
    for line in "ads.example  # why".lines() {
        const name = (line.split("#").next() ?? "").trim(); // #error(S016): the part in front of the first one is 'line.before("#")'
        _ = name;
    }
    while (true) {
        const got = try sock.recv_from(sys, &buf);
        const data = buf[0..got.len];
        const name = data.before("#").trim();
        try g.spawn(|| => answer(got.from, name, data)); // #error(S119): looks at 'got' and 'name' and 'data' themselves, which the next turn of the loop has changed by then: hand them over as arguments, '|got: Datagram, name: []const u8, data: []u8| => …, .{ got, name, data }'
    }
}
