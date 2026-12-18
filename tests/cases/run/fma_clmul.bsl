// #fma（只舍入一次：0.1 * 10 - 1 融合的不是 0）、#clmul（64 位、64 × 64 的全乘积、128 位的低 128 位）：自己的后端用 vfmadd、pclmulqdq，和 LLVM 的结果一样
// #output: 4363988038922010624 4377498837804122112 847249408
// #output: 113427455640312821154458202477256070485 7252659225396352525 6338253004682921869635749937167
import std.io;

fn fused(a: f64, b: f64, c: f64) f64 {
    return #fma(a, b, c);
}

fn fused32(a: f32, b: f32, c: f32) f32 {
    return #fma(a, b, c);
}

fn cl(a: u64, b: u64) u128 {
    return #clmul(a as u128, b as u128);
}

fn cl64(a: u64, b: u64) u64 {
    return #clmul(a, b);
}

fn cl_full(a: u128, b: u128) u128 {
    return #clmul(a, b);
}

pub fn main() void {
    // 0.1 * 10 - 1：分开算是 0，融合的是 0.1 的舍入误差 5.55e-17
    const e = 1.0 + 1.0 / 4503599627370496.0;
    io.println($"{#bit_cast(u64, fused(0.1, 10, -1))} {#bit_cast(u64, fused(e, e, -1))} {#bit_cast(u32, fused32(0.1, 10, -1))}");
    io.println($"{cl(0xffffffffffffffff, 0xffffffffffffffff)} {cl64(0x87, 0x1234567890abcdef)} {cl_full((1 << 100) | 3, (1 << 70) | 5)}");
}