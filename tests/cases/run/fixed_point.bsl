// 二进制定点 #Fixed(T, F)（syntax.md 第 2 节，数的类型 ④）：存的是整数 raw，值是 raw / 2^F；* / 是 llvm.smul.fix / sdiv.fix（向下取整），
// + - 比较是 raw 上的整数运算；字面量舍入到最近的一格；写出来是最短的、读回来一样的十进制；还有 std 的复数 math.Complex
// #stage0: skip C++ 版的第 0 级没有 #Fixed
// #output: q16 1.5 0.1 2.15001 0.5 -2.75 -1.5 true true 2.75 -2.75
// #output: precise 0.100006 2 7 2.5 0.5 -2 1.5 32
// #output: u8 15.94 15.94 0.15001 -0.0625
// #output: complex -6+24i 5 3-4i true
import std.core.io;
import std.core.math;

const Q16 = #Fixed(i32, 16);
const Nibble = #Fixed(u8, 4);

pub fn main() void {
    const a: Q16 = 1.5;
    const b: Q16 = 0.1; // 舍入到最近的一格：6554 / 65536
    const c = a * b + 2;
    const d = a / 3;
    const e: Q16 = -2.75;
    io.println($"q16 {a} {b} {c} {d} {e} {-a} {a > b} {a == 1.5} {#abs(e)} {#min(a, e)}");
    io.println($"precise {b:.6} {a:.0} {(7 as Q16)} {(2.5 as f64) as Q16} {d as f64} {e as i32} {a as Nibble} {#bits(Q16)}");
    const u: Nibble = 15.9375;
    const tiny: Q16 = -0.0625;
    io.println($"u8 {u} {u *| u} {comptime (a * b)} {tiny / 1}");
    const z = math.Complex(f64){ .re = 3, .im = 4 };
    io.println($"complex {z * z + 1} {z.abs()} {z.conj()} {2 * z == z + z}");
}
