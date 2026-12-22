//*
LLVM 在裸的 wasm 上会调的运行时函数（compiler-rt 的那一份里要的几个，用 basalt 写）：目标是 wasm64-none 时编译器同 rt.bsl 一起总把它读进来
（selfhost/front/load/runtime.bsl 的 bare_runtime），不用 import。带 bulk-memory 时 llvm.memcpy 这些直接成 memory.copy / memory.fill，
memcmp、bcmp、strlen 和显式调的 memcpy 这几个还要；这个模块的函数带 "no-builtins"（load.Unit.runtime），循环不会被换成调它们自己。
128 位整数的乘、移位在 std/core/math/soft/soft_ti.bsl（wasm 都读），除法、软浮点在 std 的 soft_int_abi、soft_f128_abi（按目标读）。
同 std.cortex_m 的 builtins.bsl 的内存那段：两份都要在各自的运行时包里（"no-builtins" 按模块给），所以没有抽成一份
*//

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
