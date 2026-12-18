//! 不链 C 库（toolchain.md 第 3 节的 ④）时各系统共用的 C 库的那几样：atexit、bf16 转换、strlen / wcslen、memcmp、
//! #cpu_supports 读的 __cpu_model（cpuid）。进程入口、memcpy 这些按系统的调用约定在 crt.<系统>.bsl。现在只有 x86_64。

// atexit：程序自己（C 的写法）登记的；C 标准保证至少 32 个
var exit_handlers: [32]*fn () void = undefined;
var exit_count: u32 = 0;
var exit_lock: u32 = 0;

export fn atexit(f: *fn () void) i32 {
    while (#atomic_cmpxchg(&exit_lock, 0, 1, .acquire, .relaxed) != null) {}
    defer #atomic_store(&exit_lock, 0, .release);
    if (exit_count == exit_handlers.len) return -1;
    exit_handlers[exit_count] = f;
    exit_count += 1;
    return 0;
}

// f32 → bf16（compiler-rt 的 __truncsfbf2）：就近舍入到偶数，NaN 留成 NaN（静默的）
export fn __truncsfbf2(a: f32) bf16 {
    const bits = #bit_cast(u32, a);
    if ((bits & 0x7fffffff) > 0x7f800000) return #bit_cast(bf16, #trunc(u16, (bits >> 16) | 0x40));
    const rounded = bits +% 0x7fff +% ((bits >> 16) & 1);
    return #bit_cast(bf16, #trunc(u16, rounded >> 16));
}

// exit 先跑这些（倒着）：只跑一遍，别的线程同时 exit 时谁先换走计数谁跑
pub fn run_atexit() void {
    var n = #atomic_rmw(&exit_count, .xchg, 0, .acq_rel);
    while (n > 0) {
        n -= 1;
        exit_handlers[n]();
    }
}

// LLVM 把数到 0 为止的循环认成 strlen / wcslen 的调用（这个模块带 no-builtins，这两个自己不会被换）
export fn strlen(s: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

export fn wcslen(s: [*:0]const u16) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

export fn memcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i]) return a[i] as i32 - b[i] as i32;
    }
    return 0;
}

// ---------------------------------------------------------------- #cpu_supports 读的 __cpu_model / __cpu_features2
// 照 compiler-rt 的 cpu_model/x86.c（getAvailableFeatures）：位号是 LLVM 的 ProcessorFeatures（selfhost/front/sema/builtins.bsl 的
// cpu_features 的下标），0～31 在 __cpu_model.features、32～127 在 __cpu_features2。进程入口（mainCRTStartup、_start）填一次

const CpuModel = struct { vendor: u32 = 0, kind: u32 = 0, subtype: u32 = 0, features: u32 = 0 };

@export("__cpu_model")
var cpu_model: CpuModel = .{};

@export("__cpu_features2")
var cpu_features2: [3]u32 = .{ 0, 0, 0 };

// cpuid(leaf, sub)：eax、ebx、ecx、edx。不写成 naked：参数按约束放进寄存器，两种调用约定（Win64、System V）都对
fn cpuid(leaf: u32, sub: u32, out: *[4]u32) void {
    #asm(
        \\movl {0}, %eax
        \\movl {1}, %ecx
        \\cpuid
        \\movl %eax, ({2})
        \\movl %ebx, 4({2})
        \\movl %ecx, 8({2})
        \\movl %edx, 12({2})
        , .{ .in = .{ .{ "r", leaf }, .{ "r", sub }, .{ "r", out } }, .clobber = .{ "eax", "ebx", "ecx", "edx", "memory" } });
}

fn set(f: *[4]u32, n: u32) void {
    f[n / 32] |= (1 as u32) << ((n % 32) as u5);
}

fn bit(f: *const [4]u32, n: u32) bool {
    return (f[n / 32] >> ((n % 32) as u5)) & 1 != 0;
}

fn has(r: u32, n: u5) bool {
    return (r >> n) & 1 != 0;
}

pub fn detect_cpu() void {
    var f = [4]u32{ 0, 0, 0, 0 };
    var r: [4]u32 = undefined;
    cpuid(0, 0, &r);
    const max_leaf = r[0];
    cpu_model.vendor = if (r[1] == 0x756e6547) 1 else if (r[1] == 0x68747541) 2 else 3; // Intel、AMD、别的
    if (max_leaf < 1) return;
    cpuid(1, 0, &r);
    const ecx1 = r[2];
    const edx1 = r[3];
    if (has(edx1, 15)) set(&f, 0); // cmov
    if (has(edx1, 23)) set(&f, 1); // mmx
    if (has(edx1, 25)) set(&f, 3); // sse
    if (has(edx1, 26)) set(&f, 4); // sse2
    if (has(ecx1, 0)) set(&f, 5); // sse3
    if (has(ecx1, 1)) set(&f, 19); // pclmul
    if (has(ecx1, 9)) set(&f, 6); // ssse3
    if (has(ecx1, 13)) set(&f, 39); // cx16
    if (has(ecx1, 19)) set(&f, 7); // sse4.1
    if (has(ecx1, 20)) set(&f, 8); // sse4.2
    if (has(ecx1, 22)) set(&f, 47); // movbe
    if (has(ecx1, 23)) set(&f, 2); // popcnt
    if (has(ecx1, 25)) set(&f, 18); // aes
    if (has(ecx1, 26)) set(&f, 68); // xsave
    if (has(ecx1, 30)) set(&f, 56); // rdrnd
    // 系统存不存 AVX、AVX-512 的寄存器（XCR0）
    var xcr0: u32 = 0;
    if (has(ecx1, 27)) xcr0 = #asm("xgetbv", .{ .out = .{ "={eax}", u32 }, .in = .{.{ "{ecx}", 0 as u32 }}, .clobber = .{"edx"} });
    const avx_save = has(ecx1, 27) and (xcr0 & 6) == 6;
    const avx512_save = avx_save and (xcr0 & 0xe0) == 0xe0;
    if (avx_save and has(ecx1, 28)) set(&f, 9); // avx
    if (avx_save and has(ecx1, 12)) set(&f, 14); // fma
    if (avx_save and has(ecx1, 29)) set(&f, 41); // f16c
    if (max_leaf >= 7) {
        cpuid(7, 0, &r);
        const b = r[1];
        const c = r[2];
        const d = r[3];
        if (has(b, 0)) set(&f, 42); // fsgsbase
        if (has(b, 2)) set(&f, 60); // sgx
        if (has(b, 3)) set(&f, 16); // bmi
        if (avx_save and has(b, 5)) set(&f, 10); // avx2
        if (has(b, 8)) set(&f, 17); // bmi2
        if (has(b, 11)) set(&f, 58); // rtm
        if (avx512_save and has(b, 16)) set(&f, 15); // avx512f
        if (avx512_save and has(b, 17)) set(&f, 22); // avx512dq
        if (has(b, 18)) set(&f, 57); // rdseed
        if (has(b, 19)) set(&f, 34); // adx
        if (avx512_save and has(b, 21)) set(&f, 25); // avx512ifma
        if (has(b, 23)) set(&f, 36); // clflushopt
        if (has(b, 24)) set(&f, 37); // clwb
        if (avx512_save and has(b, 28)) set(&f, 23); // avx512cd
        if (has(b, 29)) set(&f, 61); // sha
        if (avx512_save and has(b, 30)) set(&f, 21); // avx512bw
        if (avx512_save and has(b, 31)) set(&f, 20); // avx512vl
        if (avx512_save and has(c, 1)) set(&f, 24); // avx512vbmi
        if (has(c, 4)) set(&f, 52); // pku
        if (has(c, 5)) set(&f, 66); // waitpkg
        if (avx512_save and has(c, 6)) set(&f, 27); // avx512vbmi2
        if (has(c, 7)) set(&f, 62); // shstk
        if (has(c, 8)) set(&f, 28); // gfni
        if (avx_save and has(c, 9)) set(&f, 65); // vaes
        if (avx_save and has(c, 10)) set(&f, 29); // vpclmulqdq
        if (avx512_save and has(c, 11)) set(&f, 30); // avx512vnni
        if (avx512_save and has(c, 12)) set(&f, 31); // avx512bitalg
        if (avx512_save and has(c, 14)) set(&f, 26); // avx512vpopcntdq
        if (has(c, 22)) set(&f, 55); // rdpid
        if (has(c, 25)) set(&f, 35); // cldemote
        if (has(c, 27)) set(&f, 49); // movdiri
        if (has(c, 28)) set(&f, 48); // movdir64b
        if (has(c, 29)) set(&f, 40); // enqcmd
        if (avx512_save and has(d, 8)) set(&f, 33); // avx512vp2intersect
        if (has(d, 14)) set(&f, 59); // serialize
        if (has(d, 16)) set(&f, 64); // tsxldtrk
        if (has(d, 18)) set(&f, 51); // pconfig
        if (avx512_save and has(d, 23)) set(&f, 80); // avx512fp16
        cpuid(7, 1, &r);
        if (avx_save and has(r[0], 4)) set(&f, 79); // avxvnni
        if (avx512_save and has(r[0], 5)) set(&f, 32); // avx512bf16
    }
    if (max_leaf >= 0xd) {
        cpuid(0xd, 1, &r);
        if (has(r[0], 0)) set(&f, 70); // xsaveopt
        if (has(r[0], 1)) set(&f, 69); // xsavec
        if (has(r[0], 3)) set(&f, 71); // xsaves
    }
    cpuid(0x80000000, 0, &r);
    const max_ext = r[0];
    if (max_ext >= 0x80000001) {
        cpuid(0x80000001, 0, &r);
        const c = r[2];
        if (has(c, 0)) set(&f, 43); // sahf
        if (has(c, 5)) set(&f, 46); // lzcnt
        if (has(c, 6)) set(&f, 11); // sse4a
        if (has(c, 8)) set(&f, 53); // prfchw
        if (avx_save and has(c, 11)) set(&f, 13); // xop
        if (has(c, 15)) set(&f, 45); // lwp
        if (avx_save and has(c, 16)) set(&f, 12); // fma4
        if (has(c, 21)) set(&f, 63); // tbm
        if (has(c, 29)) set(&f, 50); // mwaitx
        if (has(r[3], 29)) set(&f, 44); // 64bit
    }
    if (max_ext >= 0x80000008) {
        cpuid(0x80000008, 0, &r);
        if (has(r[1], 0)) set(&f, 38); // clzero
        if (has(r[1], 9)) set(&f, 67); // wbnoinvd
    }
    // x86-64 的级别（同 compiler-rt：基线是 64 位都有的那几样）
    const v1 = bit(&f, 0) and bit(&f, 1) and bit(&f, 3) and bit(&f, 4);
    const v2 = v1 and bit(&f, 39) and bit(&f, 43) and bit(&f, 2) and bit(&f, 5) and bit(&f, 7) and bit(&f, 8) and bit(&f, 6);
    const v3 = v2 and bit(&f, 9) and bit(&f, 10) and bit(&f, 16) and bit(&f, 17) and bit(&f, 41) and bit(&f, 14) and bit(&f, 46) and bit(&f, 47) and bit(&f, 68);
    const v4 = v3 and bit(&f, 21) and bit(&f, 23) and bit(&f, 22) and bit(&f, 20);
    if (v1) set(&f, 81);
    if (v2) set(&f, 82);
    if (v3) set(&f, 83);
    if (v4) set(&f, 84);
    cpu_model.features = f[0];
    cpu_features2 = .{ f[1], f[2], f[3] };
}

// ---------------------------------------------------------------- <stdlib.h> 的整数小函数

export fn abs(x: i32) i32 {
    return if (x < 0) 0 -% x else x;
}

export fn labs(x: i64) i64 {
    return if (x < 0) 0 -% x else x;
}

export fn llabs(x: i64) i64 {
    return labs(x);
}

const Div = struct { quot: i32, rem: i32 };
const LongDiv = struct { quot: i64, rem: i64 };

export fn div(a: i32, b: i32) Div {
    return .{ .quot = a / b, .rem = a % b };
}

export fn ldiv(a: i64, b: i64) LongDiv {
    return .{ .quot = a / b, .rem = a % b };
}

export fn lldiv(a: i64, b: i64) LongDiv {
    return ldiv(a, b);
}
