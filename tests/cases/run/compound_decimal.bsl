// 十进制、定点的 += -= *= /= %=：同 a = a + b；左边里的调用只算一次；编译期跑的也一样
// #output: d128 2.7 2.0 6.0 1.5 0.5
// #output: q16 1.5 0.75 1.5 1
// #output: once 3.75 1
// #output: comptime 12.5
import std.io;

const Q16 = #Fixed(i32, 16);
const Cart = struct { sums: [2]d64 };

var asked: u32 = 0;

fn which() usize {
    asked += 1;
    return 1;
}

fn total() d64 {
    var x: d64 = 0;
    for i in [0..5) { x += 2.5; _ = i; }
    return x;
}

pub fn main() void {
    var x: d128 = 1.5;
    x += 1.2;
    const a = x;
    x -= 0.7;
    const b = x;
    x *= 3;
    const c = x;
    x /= 4;
    const d = x;
    x %= 1;
    io.println($"d128 {a} {b} {c} {d} {x}");
    var q: Q16 = 1.25;
    q += 0.25;
    const e = q;
    q *= 0.5;
    const f = q;
    q /= 0.5;
    const g = q;
    q -= 0.5;
    io.println($"q16 {e} {f} {g} {q}");
    var cart = Cart{ .sums = .{ 1, 2.5 } };
    cart.sums[which()] += 1.25;
    io.println($"once {cart.sums[1]} {asked}");
    io.println($"comptime {comptime total()}");
}
