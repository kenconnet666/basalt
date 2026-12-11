// std.core.simd（std.md 第 4 节）：#cpu_supports（默认目标 x86-64-v3，avx2 一定有）、非规格化浮点清零（MXCSR 按线程）、
// 默认的向量宽度、传 NaN 的 minimum / maximum（#min 取不是 NaN 的那个）；#black_box 让优化器看不见值
// #output: cpu true true true
// #output: lanes 8 4 32
// #output: denormal before true flushed true after true
// #output: nan true true 1 -0
// #release
import std.core.io;
import std.core.simd;

pub fn main() void {
    const v4 = simd.has("x86-64-v3");
    io.println($"cpu {simd.has("sse2")} {simd.has("avx2")} {v4}");
    io.println($"lanes {simd.lanes(f32)} {simd.lanes(f64)} {simd.lanes(u8)}");

    // 编译器以为浮点环境是默认的：常量、x * 1.0 编译时就折掉了，不经 MXCSR；#black_box 让每次都真乘一遍
    const tiny: f32 = 1e-40; // 非规格化的
    const keep = #black_box(tiny) * #black_box(1.0 as f32) != 0;
    simd.set_flush_denormals(true);
    const gone = #black_box(tiny) * #black_box(1.0 as f32) == 0 and simd.flush_denormals();
    simd.set_flush_denormals(false);
    const back = #black_box(tiny) * #black_box(1.0 as f32) != 0 and !simd.flush_denormals();
    io.println($"denormal before {keep} flushed {gone} after {back}");

    const nan: f64 = 0.0 / 0.0;
    const m1 = simd.minimum(nan, 1.0);
    const m2 = simd.maximum(1.0, nan);
    io.println($"nan {m1 != m1} {m2 != m2} {#min(nan, 1.0)} {simd.minimum(-0.0 as f64, 0.0)}");
}
