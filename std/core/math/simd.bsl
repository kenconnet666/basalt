//*
SIMD 的辅助（std.md 第 4 节）：运行时查 CPU 特性、非规格化浮点清零、默认的向量宽度、传 NaN 的最小 / 最大值。

    if (simd.has("avx512f")) fast_path() else normal_path();   // 配 @target("avx512f") 写的那份
    simd.set_flush_denormals(true);                              // 这个线程里非规格化的浮点当 0（x86 的 MXCSR、aarch64 的 FPCR）

- 默认目标 x86-64-v3（AVX2、FMA、BMI2）：has("avx2") 在能跑我们程序的机器上总是 true；更高的（avx512f、x86-64-v4）才要查。
  aarch64（基线 armv8-a，NEON 都有）的名字同 LLVM 的函数多版本（aes、sha2、crc、lse、dotprod、sve……）；构建时 --cpu= 选档（syntax.md 第 6.2 节）
- set_flush_denormals 是按线程的（x86 的 MXCSR、aarch64 的 FPCR）：std 的线程起来时按 thread.spawn 的 .flush_denormals 设（默认关，不看创建它的线程）
- 语言的 #min / #max 取不是 NaN 的那个、-0.0 算比 +0.0 小（llvm.minimumnum）；要 NaN 传下去的用 minimum / maximum
- simd.each(N, xs, ys) |x, y| { … }：按 N 个一批切循环（同 Mojo 的 vectorize），尾随块贴两遍——一遍 x、y 是
  *#Vector(N, T)，尾部一遍是 *#Vector(1, T)（一个一个；块里照样能用 #reduce_add 这些按向量的内建，标量自动广播）；
  ys 那边改了的写回去，xs 只读。语言为它加了“每次贴时按实参定类型”的块参数（Fn($X, $Y) void，syntax.md 第 13.1 节）
*//

import builtin;

// 这台机器有没有 feature（名字编译期查）：x86 是 clang 的 __builtin_cpu_supports 认的（sse4.2、avx2、bmi2、avx512f、x86-64-v4……），
// aarch64 是 LLVM 函数多版本的叫法（neon、dotprod、sve2、i8mm……）。--cpu 的档一定有的检查时就是 true（判断和另一支都消掉），
// 基线以上的才运行时查（x86 读 __cpu_model，aarch64 问运行时：AT_HWCAP / sysctl）
pub inline fn has(comptime feature: []const u8) bool {
    return #cpu_supports(feature);
}

const ftz_daz: u32 = 0x8040; // x86 的 MXCSR 的 FTZ（第 15 位）、DAZ（第 6 位）
const fpcr_fz: u64 = 1 << 24; // aarch64 的 FPCR 的 FZ（输入、输出的非规格化都当 0）

// 这个线程里非规格化的浮点当 0（算得快；结果在 0 附近不再精确）
pub fn set_flush_denormals(on: bool) void {
    if (builtin.arch == "aarch64") {
        const r = #read_fpcr();
        #write_fpcr(if (on) r | fpcr_fz else r & ~fpcr_fz);
    } else if (builtin.arch == "x86_64") {
        const m = #read_mxcsr();
        #write_mxcsr(if (on) m | ftz_daz else m & ~ftz_daz);
    } // riscv64 的 fcsr、loongarch64 的 fcsr0 没有把非规格化数当 0 的模式，什么都不做
}

pub fn flush_denormals() bool {
    if (builtin.arch == "aarch64") {
        return #read_fpcr() & fpcr_fz != 0;
    } else if (builtin.arch == "x86_64") {
        return #read_mxcsr() & ftz_daz == ftz_daz;
    } else {
        return false; // riscv64、loongarch64：一直按 IEEE 算非规格化数
    }
}

// 目标的默认向量宽度（x86-64-v3 的 AVX2 是 256 位、aarch64 的 NEON 是 128 位）上一个向量放几个 T
pub fn lanes(T: type) usize {
    return #lanes(T);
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

// ---------------------------------------------------------------- each

//*
按向量宽度切循环：先 N 个一批，尾部一个一个；块的 x 指着读出来的一批（只读），y 指着 ys 的那一批（改了写回去）。
两个切片要一样长（debug 档查）。

    simd.each(8, xs, ys) |x, y| {
        y.* = x.* * a + y.*;          // a 是标量：自动广播
    };
*//
pub inline fn each(comptime N: usize, xs: []const $T, ys: []T, body: Fn($X, $Y) void) void {
    if (xs.len != ys.len) #panic("simd.each: xs and ys have different lengths");
    var i: usize = 0;
    while (i + N <= xs.len) : (i += N) {
        const vx = #load(#Vector(N, T), xs[i..]);
        var vy = #load(#Vector(N, T), ys[i..]);
        body(&vx, &vy);
        #store(ys[i..], vy);
    }
    while (i < xs.len) : (i += 1) {
        const sx = #Vector(1, T){xs[i]};
        var sy = #Vector(1, T){ys[i]};
        body(&sx, &sy);
        ys[i] = sy[0];
    }
}

// 只有一个切片（就地改）：同 each，块只有一个 y
pub inline fn each_mut(comptime N: usize, ys: []$T, body: Fn($Y) void) void {
    var i: usize = 0;
    while (i + N <= ys.len) : (i += N) {
        var vy = #load(#Vector(N, T), ys[i..]);
        body(&vy);
        #store(ys[i..], vy);
    }
    while (i < ys.len) : (i += 1) {
        var sy = #Vector(1, T){ys[i]};
        body(&sy);
        ys[i] = sy[0];
    }
}
