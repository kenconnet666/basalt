//*
SIMD 的辅助（std.md 第 4 节）：运行时查 CPU 特性、非规格化浮点清零、默认的向量宽度、传 NaN 的最小 / 最大值。

    if (simd.has("avx512f")) fast_path() else normal_path();   // 配 @target("avx512f") 写的那份
    simd.set_flush_denormals(true);                              // 这个线程里非规格化的浮点当 0（x86 的 MXCSR、aarch64 的 FPCR）

- 默认目标 x86-64-v3（AVX2、FMA、BMI2）：has("avx2") 在能跑我们程序的机器上总是 true；更高的（avx512f、x86-64-v4）才要查。
  aarch64（基线 armv8-a，NEON 都有）的名字同 LLVM 的函数多版本（aes、sha2、crc、lse、dotprod、sve……），Linux 上读内核给的 AT_HWCAP
- set_flush_denormals 是按线程的（x86 的 MXCSR、aarch64 的 FPCR）：std 的线程起来时按 thread.spawn 的 .flush_denormals 设（默认关，不看创建它的线程）
- 语言的 #min / #max 取不是 NaN 的那个、-0.0 算比 +0.0 小（llvm.minimumnum）；要 NaN 传下去的用 minimum / maximum
- simd.each(N, xs, ys) |x, y| { … }：按 N 个一批切循环（同 Mojo 的 vectorize），尾随块贴两遍——一遍 x、y 是
  *#Vector(N, T)，尾部一遍是 *#Vector(1, T)（一个一个；块里照样能用 #reduce_add 这些按向量的内建，标量自动广播）；
  ys 那边改了的写回去，xs 只读。语言为它加了“每次贴时按实参定类型”的块参数（Fn($X, $Y) void，syntax.md 第 13.1 节）
*//

import builtin;

// 这台机器有没有 feature（名字编译期查）：x86 是 clang 的 __builtin_cpu_supports 认的（sse4.2、avx2、bmi2、avx512f、x86-64-v4……），
// aarch64 是下面 hwcaps 表里的
pub inline fn has(comptime feature: []const u8) bool {
    if (builtin.arch == "aarch64") {
        const h = comptime hwcap_of(feature);
        return getauxval(if (h.word == 2) at_hwcap2 else at_hwcap) & ((1 as u64) << h.bit) != 0;
    }
    return #cpu_supports(feature);
}

// aarch64 Linux 的特性位：内核的 arch/arm64/include/uapi/asm/hwcap.h（HWCAP_* 在 AT_HWCAP、HWCAP2_* 在 AT_HWCAP2）
const Hwcap = struct { name: []const u8, word: u8, bit: u6 };
const hwcaps = [_]Hwcap{
    .{ .name = "fp", .word = 1, .bit = 0 },       .{ .name = "neon", .word = 1, .bit = 1 },     .{ .name = "aes", .word = 1, .bit = 3 },
    .{ .name = "pmull", .word = 1, .bit = 4 },    .{ .name = "sha1", .word = 1, .bit = 5 },     .{ .name = "sha2", .word = 1, .bit = 6 },
    .{ .name = "crc", .word = 1, .bit = 7 },      .{ .name = "lse", .word = 1, .bit = 8 },      .{ .name = "fp16", .word = 1, .bit = 9 },
    .{ .name = "rdm", .word = 1, .bit = 12 },     .{ .name = "jscvt", .word = 1, .bit = 13 },   .{ .name = "fcma", .word = 1, .bit = 14 },
    .{ .name = "rcpc", .word = 1, .bit = 15 },    .{ .name = "sha3", .word = 1, .bit = 17 },    .{ .name = "sm4", .word = 1, .bit = 19 },
    .{ .name = "dotprod", .word = 1, .bit = 20 }, .{ .name = "sve", .word = 1, .bit = 22 },     .{ .name = "dit", .word = 1, .bit = 24 },
    .{ .name = "sb", .word = 1, .bit = 29 },      .{ .name = "sve2", .word = 2, .bit = 1 },     .{ .name = "i8mm", .word = 2, .bit = 13 },
    .{ .name = "bf16", .word = 2, .bit = 14 },    .{ .name = "rng", .word = 2, .bit = 16 },     .{ .name = "bti", .word = 2, .bit = 17 },
    .{ .name = "mte", .word = 2, .bit = 18 },     .{ .name = "sme", .word = 2, .bit = 23 },
};

fn hwcap_of(comptime name: []const u8) Hwcap {
    for (hwcaps) |h| {
        if (h.name == name) return h;
    }
    #compile_error($"simd.has: '{name}' isn't an aarch64 feature it knows (neon, aes, sha2, crc, lse, dotprod, sve, sve2, i8mm, bf16 …)");
}

const at_hwcap: u64 = 16;
const at_hwcap2: u64 = 26;
extern fn getauxval(kind: u64) u64; // glibc（aarch64 Linux 上 unsigned long 是 64 位）

const ftz_daz: u32 = 0x8040; // x86 的 MXCSR 的 FTZ（第 15 位）、DAZ（第 6 位）
const fpcr_fz: u64 = 1 << 24; // aarch64 的 FPCR 的 FZ（输入、输出的非规格化都当 0）

// 这个线程里非规格化的浮点当 0（算得快；结果在 0 附近不再精确）
pub fn set_flush_denormals(on: bool) void {
    if (builtin.arch == "aarch64") {
        const r = #read_fpcr();
        #write_fpcr(if (on) r | fpcr_fz else r & ~fpcr_fz);
    } else {
        const m = #read_mxcsr();
        #write_mxcsr(if (on) m | ftz_daz else m & ~ftz_daz);
    }
}

pub fn flush_denormals() bool {
    if (builtin.arch == "aarch64") {
        return #read_fpcr() & fpcr_fz != 0;
    } else {
        return #read_mxcsr() & ftz_daz == ftz_daz;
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
