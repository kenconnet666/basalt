// 数组、向量的类型上问有几个：T.len，同值上的 xs.len；编译期常量，能当数组的长度（2027-01-02：以前只好拿大小去除，三个分量的向量除出来是四）
// #output: 8 3 4
// #output: 3 [5, 7, 9]
// #output: 6 of i16
import std.io;

const V = #Vector(3, f32);

fn parts(v: $W) [W.len]#elem(W) { return each(W, |i| => v[i]); }

fn each(W: type, f: Fn(usize) #elem(W)) [W.len]#elem(W) {
    var out: [W.len]#elem(W) = undefined;
    for *x, i in &out, [0 as usize ..) { x.* = f(i); }
    return out;
}

fn about(T: type) void {
    if (#type_kind(T) != .array) #compile_error("an array");
    io.println($"{T.len} of {#type_name(#elem(T))}");
}

pub fn main() void {
    const A = [3]i32;
    io.println($"{([8]u8).len} {V.len} {(#Vector(4, u16)).len}");
    const p = parts(V{ 5, 7, 9 });
    io.println($"{A.len} {p:?}");
    about([6]i16);
}
