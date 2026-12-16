// 给优化器的写法（syntax.md 第 4.1、6.2 节）：循环上的 @float_mode、@vectorize(.independent / .require)、#assume_aligned、#store 的 .nontemporal；
// 结果和不写一样（这些只影响生成的代码：release 档的优化备注里循环向量化了）
// #output: sum 36, scattered 2 4 6 8 10 12 14 16, copied 1 8, streamed 7 7
// #release
import std.io;

const F8 = #Vector(8, f32);

fn sum(xs: []const f32) f32 {
    var s: f32 = 0;
    @vectorize(.require) // release 档没向量化就是错误 S032
    @float_mode(.fast)
    for x in xs { s += x; }
    return s;
}

fn scatter_add(ys: []f32, idx: []const u32, xs: []const f32) void {
    @vectorize(.independent)
    for i in [0..xs.len) { ys[idx[i]] += xs[i]; }
}

fn copy(dst: []f32, src: []const f32) void {
    #assume_aligned(dst, 32);
    #assume_aligned(src, 32);
    for *d, x in dst, src { d.* = x; }
}

pub fn main() void {
    const xs = [_]f32{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var ys = [_]f32{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const idx = [_]u32{ 7, 6, 5, 4, 3, 2, 1, 0 };
    scatter_add(&ys, &idx, &.{ 8, 7, 6, 5, 4, 3, 2, 1 });
    io.print($"sum {sum(&xs)}, scattered");
    for y in ys { io.print($" {y}"); }
    @align(32) var a: [8]f32 = undefined;
    @align(32) var b: [8]f32 = xs;
    copy(&a, &b);
    var c: [16]f32 = undefined;
    #store(c[0..], #splat(F8, 7.0), .{ .nontemporal = true });
    #store(c[8..], #splat(F8, 7.0), .{ .nontemporal = true });
    io.println($", copied {a[0]} {a[7]}, streamed {c[0]} {c[15]}");
}
