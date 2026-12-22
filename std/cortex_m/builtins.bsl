//*
LLVM 在 Cortex-M 上会调的运行时函数（compiler-rt 的 builtins 那一份，用 basalt 写；syntax.md 第 19.3 节）：目标是 Cortex-M 时编译器
同 rt.bsl 一起总把它读进来（selfhost/front/load/runtime.bsl 的 bare_runtime），不用 import；没用到的链接时按段删掉（--gc-sections）。
- 内存和字符串：memcpy / memmove / memset / memcmp / bcmp / strlen（LLVM 会把数到 0 的循环换成调 strlen）；
  这个模块的函数带 "no-builtins"（load.Unit.runtime），里面的循环不会被换成调它们自己；
- 半精度的转换、整数次幂（#powi）。
ARM 的 RTABI 那些（__aeabi_mem*、整数除法、M0 上 64 位的乘和移位、软浮点的运算和转换）在 std.core.math.soft_aeabi：
32 位 ARM 的 Linux 不链 C 库时也要，同一份（编译器和这个文件一起读进来）。
**这里的实现不能用它们自己实现的那种运算**（会调回自己），见 soft_int / soft_float 的说明。
*//

import std.core.math.soft_float.{Soft};

const F = Soft(f32);
const D = Soft(f64);

// ---------------------------------------------------------------- 内存（结构体的拷贝、清零；ARM 的 EABI 先叫 __aeabi_* 这些）

export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    for i in [0..n) { dst[i] = src[i]; }
    return dst;
}

export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    if (#int_from_ptr(dst) <= #int_from_ptr(src)) {
        for i in [0..n) { dst[i] = src[i]; }
    } else {
        var i = n;
        while (i > 0) {
            i -= 1;
            dst[i] = src[i];
        }
    }
    return dst;
}

export fn memset(dst: [*]u8, byte: i32, n: usize) [*]u8 {
    const b = #trunc(u8, byte);
    for i in [0..n) { dst[i] = b; }
    return dst;
}

export fn memcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i]) return a[i] as i32 - b[i] as i32;
    }
    return 0;
}

// 只比相不相等（LLVM 把 memcmp(...) == 0 换成它）
export fn bcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i]) return 1;
    }
    return 0;
}

export fn strlen(s: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

// ---------------------------------------------------------------- 格式之间（半精度的参数、返回值在 32 位寄存器的低 16 位）

export fn __aeabi_h2f(a: u32) u32 {
    return F.extend(f16, #trunc(u16, a));
}

export fn __aeabi_f2h(a: u32) u32 {
    return F.trunc(f16, a) as u32;
}

export fn __aeabi_d2h(a: u64) u32 {
    return D.trunc(f16, a) as u32;
}

// 整数次幂（#powi）：不是 RTABI 的函数，按目标本来的约定（eabihf 上浮点在 s0 / d0），所以写真的浮点类型（只按位转，不算）
export fn __powisf2(a: f32, b: i32) f32 {
    return F.from_rep(F.powi(F.rep(a), b));
}

export fn __powidf2(a: f64, b: i32) f64 {
    return D.from_rep(D.powi(D.rep(a), b));
}
