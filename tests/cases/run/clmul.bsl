// #clmul：无进位乘（GF(2) 上的多项式乘）的低位，编译期算的和运行时的一样；u64 扩成 u128 拿全部的乘积（选成 pclmulqdq）
// #output: clmul 5 15 true true
// #output: wide 0x4000000000000000 0x8000000000000000
import std.core.io;

const k = comptime #clmul(3 as u8, 3); // (x + 1)^2 = x^2 + 1

fn mul(a: u64, b: u64) u128 {
    return #clmul(a as u128, b as u128);
}

pub fn main() void {
    var a: u8 = 3;
    var b: u8 = 5;
    _ = &a;
    _ = &b;
    const run = #clmul(a, b); // (x + 1)(x^2 + 1) = x^3 + x^2 + x + 1
    const big = comptime #clmul(0xfedcba9876543210 as u128, 0x123456789 as u128);
    io.println($"clmul {k} {run} {mul(0xfedcba9876543210, 0x123456789) == big} {#clmul(0xff as u8, 0x80) == 0x80}");
    const p = mul(0x8000000000000000, 0x8000000000000001); // x^63 · (x^63 + 1)
    io.println($"wide 0x{#trunc(u64, p >> 64):x} 0x{#trunc(u64, p):x}");
}
