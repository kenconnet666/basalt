// f16 / bf16 / f80 / f128（syntax.md 第 2 节）：运算、转换、编译期的值、最短的写法和定点小数（std 的 fmt），
// 和 C 互相调（标量、装着它们的结构体按值进出、回调；C 的调用约定照 clang：SysV 的 x87 / SSEUP、Win64 传地址和 sret）
// #only: x86_64（f80 是 x87 的；C 的 __float128 也只在 x86 上）
// #not: android（那里 f80 和 f128 不能互转：NDK 的 compiler-rt 没有 __extendxftf2，检查时报错，用例 sema/f80_android）
// #output: third 0.3333 0.334 0.33333334 0.33333333333333333334 0.3333333333333333333333333333333333
// #output: tenth 0.1 0.1 bits 2e66 3dcd comptime 2e66
// #output: sizes 2 2 16 16 bits 16 80 128
// #output: convert 0.099975586 0.3333333333333333333423683514373792 0.33333333333333333334 0.334 18446744073709551615 0.3333
// #output: comptime 10 1152921504606846976 0.3125
// #output: fixed 0.3333333333333333333423684 0.3333333333333333333333333333333333172839 0.099976 2    -2.50|
// #output: vector 2 6 12 20
// #output: c 3.75 3 0.33333333333333333334 0.3333333333333333333333333333333333
// #output:   0.5 1 1.5 2
// #output:   swap 2.25 1.5
// #output:   box -0.33333333333333333334 0.6666666666666666666666666666666666
// #output:   pair 4 2.5 sum 28
// #output: callback 8.5 0.5 0.6666666666666666667
// #output:   4 3 2 1
import std.io;
import floats;

fn third(T: type) T {
    const one: T = 1.0;
    const three: T = 3.0;
    return one / three;
}

fn ld_scale(x: f80, k: i32) f80 {
    return x * (k as f80);
}

fn q_inv(x: f128) f128 {
    return 1.0 / x;
}

fn half4_rev(v: floats.half4) floats.half4 {
    return .{ .x = v.w, .y = v.z, .z = v.y, .w = v.x };
}

fn box_double(b: floats.ld_box) floats.ld_box {
    return .{ .v = b.v * 2.0 };
}

fn show4(v: floats.half4) void {
    io.println($"  {v.x} {v.y} {v.z} {v.w}");
}

pub fn main() void {
    // 最短的写法按各自的精度找
    io.println($"third {third(f16)} {third(bf16)} {third(f32)} {third(f80)} {third(f128)}");
    const h: f16 = 0.1;
    const b: bf16 = 0.1;
    io.println($"tenth {h} {b} bits {#bit_cast(u16, h):x} {#bit_cast(u16, b):x} comptime {comptime #bit_cast(u16, h):x}");
    io.println($"sizes {#size_of(f16)} {#size_of(bf16)} {#size_of(f80)} {#size_of(f128)} bits {#bits(bf16)} {#bits(f80)} {#bits(f128)}");
    // 不丢信息的方向隐式转，别的写 as
    const wide: f32 = h;
    const big: u64 = 0xffff_ffff_ffff_ffff;
    io.println($"convert {wide} {third(f80) as f128} {third(f128) as f80} {third(f16) as bf16} {big as f128} {third(f128) as f16}");
    const q4: f128 = 2.5;
    io.println($"comptime {comptime (q4 * 4.0)} {comptime ((1 << 60) as f80)} {comptime (q4 / 8.0)}");
    // 定点小数按精确的二进制值舍入
    io.println($"fixed {third(f80):.25} {third(f128):.40} {h:.6} {q4:.0} {-q4:>8.2}|");
    const v: #Vector(4, f16) = .{ 1.0, 2.0, 3.0, 4.0 };
    const v2 = v * v + v;
    io.println($"vector {v2.x} {v2.y} {v2.z} {v2.w}");
    // 调 C
    io.println($"c {floats.half_add(1.5, 2.25)} {floats.bf_twice(1.5)} {floats.ld_mul(third(f80), 1.0)} {floats.q_div(1.0, 3.0)}");
    show4(floats.half4_scale(.{ .x = 1.0, .y = 2.0, .z = 3.0, .w = 4.0 }, 0.5));
    const hf = floats.hf_swap(.{ .h = 1.5, .f = 2.25 });
    io.println($"  swap {hf.h} {hf.f}");
    io.println($"  box {floats.ld_box_neg(.{ .v = third(f80) }).v} {floats.q_box_add(.{ .v = third(f128) }, .{ .v = third(f128) }).v}");
    const bp = floats.bf_pair_sum(.{ .a = 1.5, .b = 2.5 });
    io.println($"  pair {bp.a} {bp.b} sum {floats.ld_sum(1.0, 2.0, 3.0, 4.0, 5.0, 6, 7.0)}");
    // C 调回来
    io.println($"callback {floats.ld_apply(ld_scale, 2.5)} {floats.q_apply(q_inv, 4.0)} {floats.box_apply(box_double, .{ .v = third(f80) }).v}");
    show4(floats.half4_apply(half4_rev, .{ .x = 1.0, .y = 2.0, .z = 3.0, .w = 4.0 }));
}
