// packed struct：#zero、#bits、#is_packed、当整数进出（联网的打包、写序列化时要）；地址能用 == 比（2026-12-28）
// #output: 7 1 true false
// #output: 0 false .idle 5
// #output: true false 5.0
import std.core.math;
import std.io;

const Mode = enum(u2) { idle, run, jump };
const Keys = packed struct(u7) { left: bool = false, n: u4 = 0, mode: Mode = .idle };
const Plain = struct { a: u8 };

fn whole(T: type, v: T) u64 {
    return if (comptime #is_packed(T)) v as #Int(.unsigned, #bits(T)) else 0;
}

pub fn main() void {
    io.println($"{#bits(Keys)} {#size_of(Keys)} {#is_packed(Keys)} {#is_packed(Plain)}");
    var all = #zero([3]Keys);
    all[1] = Keys{ .left = true, .n = 2 };
    io.println($"{all[0].n} {all[0].left} {all[2].mode:?} {whole(Keys, all[1])}");
    const x = io.Address.parse("127.0.0.1:80").!;
    io.println($"{x == io.Address.localhost(80)} {x == io.Address.localhost(81)} {math.distance(math.Vec2{ 1, 1 }, .{ 4, 5 }):.1}");
}
