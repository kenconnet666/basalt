//! 不链 C 库（toolchain.md 第 3 节的 ④）时各系统共用的 C 库的那几样：atexit、bf16 转换、strlen / wcslen、strcmp / strncmp、memcmp / bcmp；
//! #cpu_supports 读的 __cpu_model 在 cpu_model.bsl（链 glibc 的程序也要）。进程入口、memcpy 这些按系统的调用约定在 start.<系统>.bsl（Linux 的按架构在 linux/arch.<架构>.bsl）。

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

export fn strcmp(a: [*:0]const u8, b: [*:0]const u8) i32 {
    var i: usize = 0;
    while (a[i] != 0 and a[i] == b[i]) i += 1;
    return a[i] as i32 - b[i] as i32;
}

export fn strncmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i] or a[i] == 0) return a[i] as i32 - b[i] as i32;
    }
    return 0;
}

// LLVM 把只和 0 比的 memcmp 换成 bcmp（Linux、WASI 上）
export fn bcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i]) return 1;
    }
    return 0;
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
