//*
SIMD 的辅助（std.md 第 4 节）：运行时查 CPU 特性、非规格化浮点清零、默认的向量宽度、传 NaN 的最小 / 最大值。

    if (simd.has("avx512f")) fast_path() else normal_path();   // 配 @target("avx512f") 写的那份
    simd.set_flush_denormals(true);                              // 这个线程里非规格化的浮点当 0（MXCSR 的 FTZ / DAZ）

- 默认目标 x86-64-v3（AVX2、FMA、BMI2）：has("avx2") 在能跑我们程序的机器上总是 true；更高的（avx512f、x86-64-v4）才要查
- set_flush_denormals 是按线程的（MXCSR），新线程不继承，要的线程自己开
- 语言的 #min / #max 取不是 NaN 的那个、-0.0 算比 +0.0 小（llvm.minimumnum）；要 NaN 传下去的用 minimum / maximum
还没做：simd.each（按向量宽度切循环、尾随块贴两遍：一遍按向量、一遍按标量，要语言支持同一个块按两种类型贴）。
*//

// 这台机器有没有 feature（clang 的 __builtin_cpu_supports 认的名字：sse4.2、avx2、bmi2、avx512f、x86-64-v4……；名字编译期查）
pub inline fn has(comptime feature: []const u8) bool {
    return #cpu_supports(feature);
}

const ftz_daz: u32 = 0x8040; // MXCSR 的 FTZ（第 15 位）、DAZ（第 6 位）

// 这个线程里非规格化的浮点当 0（算得快；结果在 0 附近不再精确）
pub fn set_flush_denormals(on: bool) void {
    const m = #read_mxcsr();
    #write_mxcsr(if (on) m | ftz_daz else m & ~ftz_daz);
}

pub fn flush_denormals() bool {
    return #read_mxcsr() & ftz_daz == ftz_daz;
}

// 默认目标（AVX2，256 位）上一个向量放几个 T
pub fn lanes(T: type) usize {
    return 32 / #size_of(T);
}

// 有一个是 NaN 就是 NaN（同 IEEE 754-2019 的 minimum；-0.0 比 +0.0 小）
pub fn minimum(a: $T, b: T) T {
    if (a != a) return a;
    if (b != b) return b;
    return #min(a, b);
}

pub fn maximum(a: $T, b: T) T {
    if (a != a) return a;
    if (b != b) return b;
    return #max(a, b);
}
