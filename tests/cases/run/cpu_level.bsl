// CPU 档（syntax.md 第 6.2 节，--cpu=）：按 x86-64（v1）编——基线里的特性 simd.has 编译期就是 true，基线以上的运行时问；#lanes 按这一档的宽度
// #cpu: x86-64
// #only: x86_64（x86 的档和特性名）
// #output: sse2 true const true | avx2 const false | lanes 4
import std.core.io;
import std.core.simd;

pub fn main() void {
    const sse2 = simd.has("sse2");
    io.println($"sse2 {sse2} const {#is_constant(simd.has("sse2"))} | avx2 const {#is_constant(simd.has("avx2"))} | lanes {#lanes(f32)}");
}
