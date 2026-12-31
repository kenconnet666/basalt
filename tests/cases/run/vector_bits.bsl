// #rotl、#rotr、#byte_swap、#bit_reverse 收整数的向量（逐个分量）：转多少给一个数（每个分量一样）或者一个向量；编译期算的一样
// #output: ok
import std.io;

const V = #Vector(4, u32);
const H = #Vector(8, u16);

@inline(.never)
fn spin(v: V, n: u32) V { return #rotl(v, n) ^ #rotr(v, 3); }

@inline(.never)
fn each(v: V, n: V) V { return #rotr(v, n); }

@inline(.never)
fn turn(v: H) [2]H { return .{ #byte_swap(v), #bit_reverse(v) }; }

pub fn main() void {
    const xs = [4]u32{ 1, 0x8000_0001, 0x1234_5678, 0xffff_0000 };
    const a = spin(xs as V, 9);
    const b = each(xs as V, .{ 0, 1, 31, 40 });
    for x, i in xs, [0..) {
        const n: u32 = switch (i) { 0 => 0, 1 => 1, 2 => 31, else => 40 };
        if (a[i] != #rotl(x, 9) ^ #rotr(x, 3) or b[i] != #rotr(x, n)) #panic($"rotate {i}");
    }
    const hs = [8]u16{ 1, 2, 0x1234, 0xff00, 5, 6, 7, 0x8001 };
    const t = turn(hs as H);
    for x, i in hs, [0..) { if (t[0][i] != #byte_swap(x) or t[1][i] != #bit_reverse(x)) #panic($"bits {i}"); }
    const early = comptime #rotl(V{ 1, 2, 3, 0x8000_0000 }, 1);
    if (early[0] != 2 or early[3] != 1) #panic("comptime");
    io.println("ok");
}
