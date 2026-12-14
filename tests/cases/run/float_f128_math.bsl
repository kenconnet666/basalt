// f128 的数学函数（调 glibc 的 sqrtf128 / sinf128 这类，Windows 上编译时报错：sema/float_f128_math_windows）
// #only: linux
// #not: x86_64-linux-musl, armv7（x86_64 上 musl 没有四精度的数学函数，只有 glibc 有 sqrtf128 这些；ARM 的 long double 就是 double）
// #output: sqrt 1.414213562373095048801688724209698 floor 2 fma 6
// #output: sin true
import std.core.io;

pub fn main() void {
    var q: f128 = 2.0;
    _ = &q;
    io.println($"sqrt {#sqrt(q)} floor {#floor(q + 0.5)} fma {#fma(q, q, q)}");
    const s = #sin(q); // glibc 的 sinf128 不保证正确舍入（末位和精确值差一点），只看范围
    io.println($"sin {s > 0.90929742682568169539 and s < 0.9092974268256816954}"); // 字面量精确地落到 f128 上（数的类型 ②）
}
