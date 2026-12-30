// 编译期一格一格地填向量、矩阵（同数组）：没初始化的、清零的都行
// #output: 0 1 4 9 | 5 0 7 0
// #output: 12 | 0 1 2 3
import std.io;

const V4 = #Vector(4, i32);

fn squares() V4 {
    var v: V4 = undefined;
    for i in [0..4) { v[i] = (i * i) as i32; }
    return v;
}

fn odd() V4 {
    var v = #zero(V4);
    v[0] = 5;
    v[2] = v[0] + 2;
    return v;
}

fn ramp() #Matrix(2, 2, f32) {
    var m: #Matrix(2, 2, f32) = undefined;
    for r in [0..2) { for c in [0..2) { m[r, c] = (r * 2 + c) as f32; } }
    return m;
}

pub fn main() void {
    const a = comptime squares();
    const b = comptime odd();
    io.println($"{a[0]} {a[1]} {a[2]} {a[3]} | {b[0]} {b[1]} {b[2]} {b[3]}");
    const m = comptime ramp();
    io.println($"{comptime #reduce_add(odd())} | {m[0, 0]} {m[0, 1]} {m[1, 0]} {m[1, 1]}");
}
