// f128 的四则运算、比较、和别的浮点 / 整数互转、整数次幂：每个平台都要能编能跑（aarch64 的 macOS、Windows 的 C 运行时没有
// __addtf3 这些，用 std.core.math.soft_float 的 Soft(f128)，装模块时读进来；别的平台用自带的）
// #output: add 4.25 sub -1.75 mul 3.75 div 0.6
// #output: third 0.3333333333333333333333333333333333
// #output: cmp true false true true
// #output: conv 1.25 -3 100000000000000000000 7 255 -123456789012345678901234567
// #output: powi 1024 0.0625
import std.io;

fn third(x: f128) f128 {
    return x / 3;
}

pub fn main() void {
    const a: f128 = 1.25;
    var b: f128 = 3.0;
    const one: f128 = 1;
    io.println($"add {a + b} sub {a - b} mul {a * b} div {(a + 0.25) / 2.5}");
    io.println($"third {third(one)}");
    var nan: f128 = 0;
    nan = nan / nan;
    io.println($"cmp {a < b} {a > b} {nan != nan} {-(0 as f128) == (0 as f128)}");
    b = -3.75;
    const f: f32 = 1.25;
    const big: f64 = 1e20;
    const i: i64 = (b as i64);
    const u: u8 = 255;
    const wide: i128 = -123456789012345678901234567;
    io.println($"conv {(f as f128) as f32} {i} {(big as f128) as f64} {(7 as i32) as f128} {(u as f128) as u8} {(wide as f128) as i128}");
    var p: f128 = 2;
    var q: f128 = 1;
    for _ in [0..10) { q *= p; }
    p = 0.5;
    io.println($"powi {q} {p * p * p * p}");
}
