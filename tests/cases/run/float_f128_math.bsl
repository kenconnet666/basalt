// f128 的数学函数（调 glibc 的 sqrtf128 / sinf128 这类，Windows 上编译时报错：sema/float_f128_math_windows）
// #only: linux
// #stage0: skip C++ 版的第 0 级不认 f128
// #output: sqrt 1.414213562373095048801688724209698 floor 2 fma 6
// #output: sin true
import std.core.io;

pub fn main() void {
    var q: f128 = 2.0;
    _ = &q;
    io.println($"sqrt {#sqrt(q)} floor {#floor(q + 0.5)} fma {#fma(q, q, q)}");
    const s = #sin(q); // glibc 的 sinf128 不保证正确舍入（末位和精确值差一点），只看范围
    io.println($"sin {s > 0.9092974268 and s < 0.9092974269}"); // 字面量还是按 f64 落地（数的类型的第 ② 步）
}
