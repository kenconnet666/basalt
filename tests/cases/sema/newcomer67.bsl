// 照 Zig、Go 的直觉写一个 DNS 转发服务器：开放的枚举、按字节读写、注释去掉一截、可空的枚举问 is、循环里起协程抓了两个变量
import std.core.collections.{List};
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

const Queue = struct {
    jobs: List(u32),

    // 两条出口：一条把里面的东西交出去，一条放掉
    fn some(a: mem.Allocator, want: bool) ?struct { kind: u8, items: []u32 } {
        var out = List(u32).init(a);
        while (want) {
            out.push(1);
            if (out.items.len > 3) return .{ .kind = 1, .items = out.to_owned_slice() };
        }
        out.deinit();
        return null;
    }

    fn run(self: *Queue) void {
        var todo = self.jobs; // #error(S112): or take it out of there with 'mem.replace(&self.jobs, .{})'
        todo.deinit();
    }
};

fn name_of(T: type) []const u8 {
    if (T == u32) return "u";
    return "a" ++ name_of(#elem(T)); // #error(S002): a call runs at run time unless it says so: 'comptime "a" ++ name_of(#elem(T))'
}

const names = comptime name_of([]u32);

fn is_number(T: type) bool { return T == u32 or T == f32; }

fn twice(x: $T) f64 {
    if (is_number(T)) {
        return (x * 2) as f64; // #error(S002)
    }
    return 0;
}

const none = comptime twice("text");
