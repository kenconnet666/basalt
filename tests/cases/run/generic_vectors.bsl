// 泛型按 #Vector($N, $T)、#Matrix($R, $C, $T) 推断：分量的个数绑成编译期的 usize，元素绑成类型（calls.bsl 的 infer）
// #output: lanes 3 4 2
// #output: dot 32 14
// #output: cells 6 2 3
// #output: outer 3 8 12
import std.core.io;

fn lanes(v: #Vector($N, $T)) usize {
    _ = v;
    return N;
}

fn dot(a: #Vector($N, $T), b: #Vector(N, T)) T {
    return #reduce_add(a * b);
}

fn shape(m: #Matrix($R, $C, $T)) [3]usize {
    _ = m;
    return .{ R * C, R, C };
}

fn outer(a: #Vector($R, $T), b: #Vector($C, T)) #Matrix(R, C, T) {
    return (a as #Matrix(R, 1, T)) * (b as #Matrix(1, C, T));
}

pub fn main() void {
    const u = #Vector(3, f32){ 1, 2, 3 };
    const w = #Vector(3, f32){ 4, 5, 6 };
    const iv = #Vector(4, i32){ 1, 2, 3, 0 };
    io.println($"lanes {lanes(u)} {lanes(iv)} {lanes(#Vector(2, u8){ 1, 2 })}");
    io.println($"dot {dot(u, w)} {dot(iv, iv)}");
    const m = #Matrix(2, 3, f64){ 1, 2, 3, 4, 5, 6 };
    const s = shape(m);
    io.println($"cells {s[0]} {s[1]} {s[2]}");
    const o = outer(u, #Vector(2, f32){ 3, 4 });
    io.println($"outer {o[0, 0]} {o[1, 1]} {o[2, 1]}");
}
