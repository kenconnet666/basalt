// 默认的 CPU 档（x86-64-v3：AVX2、FMA、BMI2）：这些 simd.has 编译期就是 true；avx512f 在它以上，运行时问
// #only: x86_64（x86 的档和特性名）
// #not: android（安卓 x86_64 的默认档是 x86-64-v2，没有 AVX2）
// #output: avx2 true const true | avx512f const false | lanes 8
import std.io;
import std.core.simd;

pub fn main() void {
    io.println($"avx2 {simd.has("avx2")} const {#is_constant(simd.has("avx2"))} | avx512f const {#is_constant(simd.has("avx512f"))} | lanes {#lanes(f32)}");
}
