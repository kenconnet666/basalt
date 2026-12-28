// 两支都是字面量的 if 照另一边的类型落地，写在左边、右边、向量旁边、比较里都行（单写一个 1.1 * k 本来就行）
// #output: 3.30 1.65
// #output: 3.3 2
// #output: [2.2, 4.4] [0.55, 1.1]
// #output: true false
// #output: 250 7

import std.io;

const F2 = #Vector(2, f32);

fn scaled(on: bool, k: f32) f32 {
    return (if (on) 1.1 else 0.55) * k;
}

fn nested(v: F2, on: bool, k: f32) F2 {
    return v * ((if (on) 1.1 else 0.55) * k * k);
}

fn small(on: bool, n: u8) u8 {
    return (if (on) 200 else 2) + n;
}

pub fn main() void {
    io.println($"{scaled(true, 3):.2} {scaled(false, 3):.2}");
    const three: f64 = 3;
    const n: i32 = 1;
    io.println($"{(if (n == 1) 1.1 else 2.2) * three:.1} {(if (n == 1) 1 else 5) + n}");
    io.println($"{(if (n == 1) 2.2 else 1.0) * F2{ 1, 2 }} {nested(.{ 1, 2 }, false, 1)}");
    io.println($"{(if (n == 1) 0.5 else 4) < three} {(if (n == 1) 4 else 0) < n}");
    io.println($"{small(true, 50)} {small(false, 5)}");
}
