// 参数的个数是推断的（[$N]T、*const [$N]T），实参直接写 .{ … } / &.{ … }：个数照写了几个，元素照 T 查，不用各自写类型
// #output: 3 6.5
// #output: 2 3
// #output: 4 1
import std.io;

const V2 = #Vector(2, f32);

fn widths(ps: *const [$N]V2) [2 * N - 2]f32 {
    var out: [2 * N - 2]f32 = undefined;
    for *o in &out { o.* = 0; }
    for p, i in ps, [0..) { out[i % out.len] += p.x; }
    return out;
}

fn sum(xs: [$N]i32) i32 {
    var s: i32 = 0;
    for x in xs { s += x; }
    return s + N as i32 * 0;
}

const Side = enum { left, right };
fn lefts(xs: *const [$N]Side) usize {
    var n: usize = 0;
    for x in xs { if (x == .left) n += 1; }
    return n;
}

pub fn main() void {
    const w = widths(&.{ .{ 1, 2 }, .{ 2.5, 0 }, .{ 3, 1 } });
    var all: f32 = 0;
    for x in w { all += x; }
    io.println($"{w.len - 1} {all}");
    io.println($"{widths(&.{ .{ 1, 2 }, .{ 2, 0 } }).len} {sum(.{ 1, 2 })}");
    io.println($"{widths(&[_]V2{ .{ 1, 2 }, .{ 2, 0 }, .{ 3, 3 } }).len} {lefts(&.{ .left, .right })}");
}
