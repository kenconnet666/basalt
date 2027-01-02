//*
SIMD 的辅助（std.md 第 4 节）：运行时查 CPU 特性、非规格化浮点清零、默认的向量宽度、传 NaN 的最小 / 最大值。

    if (simd.has("avx512f")) fast_path() else normal_path();   // 配 @target("avx512f") 写的那份
    simd.set_flush_denormals(true);                              // 这个线程里非规格化的浮点当 0（x86 的 MXCSR、aarch64 的 FPCR）

- 默认目标 x86-64-v3（AVX2、FMA、BMI2）：has("avx2") 在能跑我们程序的机器上总是 true；更高的（avx512f、x86-64-v4）才要查。
  aarch64（基线 armv8-a，NEON 都有）的名字同 LLVM 的函数多版本（aes、sha2、crc、lse、dotprod、sve……）；构建时 --cpu= 选档（syntax.md 第 6.2 节）
- set_flush_denormals 是按线程的（x86 的 MXCSR、aarch64 的 FPCR）：std 的线程起来时按 thread.spawn 的 .flush_denormals 设（默认关，不看创建它的线程）
- 语言的 #min / #max 取不是 NaN 的那个、-0.0 算比 +0.0 小（llvm.minimumnum）；要 NaN 传下去的用 minimum / maximum
- simd.each(N, xs, ys, |x, y| => { … })：按 N 个一批切循环（同 Mojo 的 vectorize），回调特化两次——一遍 x、y 是
  *#Vector(N, T)，尾部一遍是 *#Vector(1, T)（一个一个；块里照样能用 #reduce_add 这些按向量的内建，标量自动广播）；
  ys 那边改了的写回去，xs 只读。语言为它加了“每次贴时按实参定类型”的块参数（Fn($X, $Y) void，syntax.md 第 13.1 节）
*//

// 这台机器有没有 feature（名字编译期查）：x86 是 clang 的 __builtin_cpu_supports 认的（sse4.2、avx2、bmi2、avx512f、x86-64-v4……），
// aarch64 是 LLVM 函数多版本的叫法（neon、dotprod、sve2、i8mm……）。--cpu 的档一定有的检查时就是 true（判断和另一支都消掉），
// 基线以上的才运行时查（x86 读 __cpu_model，aarch64 问运行时：AT_HWCAP / sysctl）
@inline(.always)
pub fn has(comptime feature: []const u8) bool {
    return #cpu_supports(feature);
}

// 这个线程里非规格化的浮点当 0（算得快；结果在 0 附近不再精确）。按架构：fp_env.x86_64.bsl（MXCSR）、fp_env.aarch64.bsl（FPCR）、
// fp_env.bsl（riscv64、loongarch64 这些没有这种模式：什么都不做）
pub fn set_flush_denormals(on: bool) void {
    fp_set_flush(on);
}

pub fn flush_denormals() bool {
    return fp_flush();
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

/// n × n 的转置（n 是 2 的幂）：第 i 个向量的第 j 格 → 第 j 个向量的第 i 格。几路并排算的（哈希、流密码）读进来、写出去用它
// 按位交换行号和列号：第 k 步把 2^k 见方的小块对角互换（行 i 和 i + 2^k 配对，掩码编译期算）；块小的先做——AVX2 / AVX-512 上
// 前两步不跨 128 位的半边
@inline(.always)
pub fn transpose(comptime n: usize, T: type, rows: [n]#Vector(n, T)) [n]#Vector(n, T) {
    var x = rows;
    const steps: usize = comptime #ctz(n);
    for k in comptime [0..steps) {
        const b: usize = 1 << k;
        for i in [0..n) {
            if (i & b == 0) {
                const lo = #shuffle(x[i], x[i + b], comptime swap_mask(n, k, false));
                const hi = #shuffle(x[i], x[i + b], comptime swap_mask(n, k, true));
                x[i] = lo;
                x[i + b] = hi;
            }
        }
    }
    return x;
}

// 第 k 步的掩码（b = 2^k）：上面那行（i）列号这一位是 0 的留自己的、是 1 的换成下面那行左边 b 个；下面那行反过来
fn swap_mask(comptime n: usize, k: usize, lower: bool) [n]u32 {
    const b = (1 as usize) << k;
    var m: [n]u32 = undefined;
    for c in [0..n) {
        if (!lower) {
            m[c] = (if (c & b == 0) c else n + c - b) as u32;
        } else {
            m[c] = (if (c & b == 0) c + b else n + c) as u32;
        }
    }
    return m;
}

test "转置：4、8、16 见方的，转两次是原来的" {
    try turned(4, u32);
    try turned(8, u32);
    try turned(16, u8);
    try turned(2, f64);
}

fn turned(comptime n: usize, T: type) !void {
    var rows: [n]#Vector(n, T) = undefined;
    for *r, i in &rows, [0..) { for j in comptime [0..n) { r.*[j] = (i * n + j) as T; } }
    const cols = transpose(n, T, rows);
    for r, i in cols, [0..) { for j in comptime [0..n) { try #expect(r[j] == (j * n + i) as T); } }
    const again = transpose(n, T, cols);
    for r, was in again, rows { try #expect(#reduce_and(r == was)); }
}

// ---------------------------------------------------------------- each

//*
按向量宽度切循环：先 N 个一批，尾部一个一个；块的 x 指着读出来的一批（只读），y 指着 ys 的那一批（改了写回去）。
两个切片要一样长（debug 档查）。

    simd.each(8, xs, ys, |x, y| => {
        y.* = x.* * a + y.*;          // a 是标量：自动广播
    });
*//
pub fn each(comptime N: usize, xs: []const $T, ys: []T, body: Fn($X, $Y) void) void {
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
pub fn each_mut(comptime N: usize, ys: []$T, body: Fn($Y) void) void {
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
