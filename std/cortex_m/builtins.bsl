//*
LLVM 在 Cortex-M 上会调的运行时函数（compiler-rt 的 builtins 那一份，用 basalt 写；syntax.md 第 19.3 节）：目标是 Cortex-M 时编译器
同 rt.bsl 一起总把它读进来（selfhost/front/load.bsl 的 bare_runtime），不用 import；没用到的链接时按段删掉（--gc-sections）。
- 内存和字符串：memcpy / memmove / memset / memcmp / bcmp / strlen（LLVM 会把数到 0 的循环换成调 strlen）和 ARM 的 __aeabi_mem*（RTABI 第 4.3.4 节）；
  这个模块的函数带 "no-builtins"（load.Unit.runtime），里面的循环不会被换成调它们自己；
- 整数：M0 没有除法、clz，32 位的核上 64 位的除法、M0 上 64 位的乘和按变量移位（std.core.math.soft_int）；
- 浮点：M0、M3 没有 FPU，M4F 只有单精度——加减乘除、比较、转换（std.core.math.soft_float 的 Soft(f32) / Soft(f64)）。

__aeabi_* 都按 RTABI 的基本调用约定（浮点也放在整数寄存器里），硬浮点的 eabihf 上也一样：所以签名都写成位模式的整数
（fn __aeabi_dadd(a: u64, b: u64) u64），两种浮点 ABI 都对得上，不用另加调用约定（自己定的）。
64 位的 divmod 按 RTABI 把商放在 r1:r0、余数放在 r3:r2，C 的约定写不出来：用 @naked 的汇编转给 __udivmoddi4。
**这里的实现不能用它们自己实现的那种运算**（会调回自己），见 soft_int / soft_float 的说明。
*//

import std.core.math.soft_int as si;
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

// ARM 的运行时 ABI（RTABI 第 4.3.4 节）：memset 的参数次序不一样（dest, n, c），memclr 是清零
export fn __aeabi_memcpy(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memcpy(dst, src, n);
}

export fn __aeabi_memcpy4(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memcpy(dst, src, n);
}

export fn __aeabi_memcpy8(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memcpy(dst, src, n);
}

export fn __aeabi_memmove(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memmove(dst, src, n);
}

export fn __aeabi_memmove4(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memmove(dst, src, n);
}

export fn __aeabi_memmove8(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memmove(dst, src, n);
}

export fn __aeabi_memset(dst: [*]u8, n: usize, byte: i32) void {
    _ = memset(dst, byte, n);
}

export fn __aeabi_memset4(dst: [*]u8, n: usize, byte: i32) void {
    _ = memset(dst, byte, n);
}

export fn __aeabi_memset8(dst: [*]u8, n: usize, byte: i32) void {
    _ = memset(dst, byte, n);
}

export fn __aeabi_memclr(dst: [*]u8, n: usize) void {
    _ = memset(dst, 0, n);
}

export fn __aeabi_memclr4(dst: [*]u8, n: usize) void {
    _ = memset(dst, 0, n);
}

export fn __aeabi_memclr8(dst: [*]u8, n: usize) void {
    _ = memset(dst, 0, n);
}

// ---------------------------------------------------------------- 整数（RTABI 第 4.3.1、4.2 节；GNU 的名字是 libgcc / compiler-rt 的）

export fn __aeabi_uidiv(n: u32, d: u32) u32 {
    return si.udivmod(u32, n, d, null);
}

export fn __aeabi_idiv(n: i32, d: i32) i32 {
    return si.sdivmod(i32, n, d, null);
}

// 商在 r0、余数在 r1：正好是 u64 的返回值（低 32 位、高 32 位）
export fn __aeabi_uidivmod(n: u32, d: u32) u64 {
    var r: u32 = 0;
    const q = si.udivmod(u32, n, d, &r);
    return ((r as u64) << 32) | (q as u64);
}

export fn __aeabi_idivmod(n: i32, d: i32) u64 {
    var r: i32 = 0;
    const q = si.sdivmod(i32, n, d, &r);
    return ((#bit_cast(u32, r) as u64) << 32) | (#bit_cast(u32, q) as u64);
}

export fn __udivmoddi4(a: u64, b: u64, rem: ?*u64) u64 {
    return si.udivmod(u64, a, b, rem);
}

export fn __divmoddi4(a: i64, b: i64, rem: ?*i64) i64 {
    return si.sdivmod(i64, a, b, rem);
}

// 被除数在 r1:r0、除数在 r3:r2；商放回 r1:r0、余数放 r3:r2（RTABI 第 4.3.1 节，C 的约定写不出来）：
// 栈上留 16 字节，[sp] 放余数的地址（__udivmoddi4 的第 5 个字），余数落在 [sp + 8]；进出都保持 8 字节对齐（同 compiler-rt、Zig）
@naked
export fn __aeabi_uldivmod() void {
    #asm(
        \\push {{r4, lr}}
        \\sub sp, #16
        \\add r4, sp, #8
        \\str r4, [sp]
        \\bl {0}
        \\ldr r2, [sp, #8]
        \\ldr r3, [sp, #12]
        \\add sp, #16
        \\pop {{r4, pc}}
        , .{ .in = .{.{ "X", __udivmoddi4 }} });
}

@naked
export fn __aeabi_ldivmod() void {
    #asm(
        \\push {{r4, lr}}
        \\sub sp, #16
        \\add r4, sp, #8
        \\str r4, [sp]
        \\bl {0}
        \\ldr r2, [sp, #8]
        \\ldr r3, [sp, #12]
        \\add sp, #16
        \\pop {{r4, pc}}
        , .{ .in = .{.{ "X", __divmoddi4 }} });
}

// M0 上 64 位的乘、按变量移位（v7-M 有 umull，LLVM 自己展开）
export fn __aeabi_lmul(a: u64, b: u64) u64 {
    return si.mul64(a, b);
}

export fn __aeabi_llsl(x: u64, n: i32) u64 {
    return si.shl64(x, #bit_cast(u32, n) & 63);
}

export fn __aeabi_llsr(x: u64, n: i32) u64 {
    return si.shr64(x, #bit_cast(u32, n) & 63);
}

export fn __aeabi_lasr(x: i64, n: i32) i64 {
    return si.sar64(x, #bit_cast(u32, n) & 63);
}

// M0 没有 clz：LLVM 调这些（结果是 int）
export fn __clzsi2(x: u32) i32 {
    return si.clz32(x) as i32;
}

export fn __clzdi2(x: u64) i32 {
    return si.clz64(x) as i32;
}

export fn __ctzsi2(x: u32) i32 {
    return si.ctz32(x) as i32;
}

export fn __ctzdi2(x: u64) i32 {
    return si.ctz64(x) as i32;
}

export fn __popcountsi2(x: u32) i32 {
    return si.popcount32(x) as i32;
}

export fn __popcountdi2(x: u64) i32 {
    return si.popcount64(x) as i32;
}

// ---------------------------------------------------------------- 单精度（RTABI 第 4.1.2 节；参数、返回值是 f32 的位模式）

export fn __aeabi_fadd(a: u32, b: u32) u32 {
    return F.add(a, b);
}

export fn __aeabi_fsub(a: u32, b: u32) u32 {
    return F.sub(a, b);
}

export fn __aeabi_frsub(a: u32, b: u32) u32 {
    return F.sub(b, a);
}

export fn __aeabi_fmul(a: u32, b: u32) u32 {
    return F.mul(a, b);
}

export fn __aeabi_fdiv(a: u32, b: u32) u32 {
    return F.div(a, b);
}

// 比较：成立是 1，不成立（含有 NaN）是 0
export fn __aeabi_fcmpeq(a: u32, b: u32) i32 {
    return if (F.compare(a, b, 1) == 0) 1 else 0;
}

export fn __aeabi_fcmplt(a: u32, b: u32) i32 {
    return if (F.compare(a, b, 1) < 0) 1 else 0;
}

export fn __aeabi_fcmple(a: u32, b: u32) i32 {
    return if (F.compare(a, b, 1) <= 0) 1 else 0;
}

export fn __aeabi_fcmpge(a: u32, b: u32) i32 {
    return if (F.compare(a, b, -1) >= 0) 1 else 0;
}

export fn __aeabi_fcmpgt(a: u32, b: u32) i32 {
    return if (F.compare(a, b, -1) > 0) 1 else 0;
}

export fn __aeabi_fcmpun(a: u32, b: u32) i32 {
    return if (F.unordered(a, b)) 1 else 0;
}

// 转成整数：向 0 截断（basalt 的 as 另外做饱和、NaN 是 0：LLVM 在调这些之前比好了）
export fn __aeabi_f2iz(a: u32) i32 {
    return F.to_int(i32, a);
}

export fn __aeabi_f2uiz(a: u32) u32 {
    return F.to_uint(u32, a);
}

export fn __aeabi_f2lz(a: u32) i64 {
    return F.to_int(i64, a);
}

export fn __aeabi_f2ulz(a: u32) u64 {
    return F.to_uint(u64, a);
}

export fn __aeabi_i2f(x: i32) u32 {
    return F.from_int(i32, x);
}

export fn __aeabi_ui2f(x: u32) u32 {
    return F.from_uint(u32, x, false);
}

export fn __aeabi_l2f(x: i64) u32 {
    return F.from_int(i64, x);
}

export fn __aeabi_ul2f(x: u64) u32 {
    return F.from_uint(u64, x, false);
}

// ---------------------------------------------------------------- 双精度（参数、返回值是 f64 的位模式）

export fn __aeabi_dadd(a: u64, b: u64) u64 {
    return D.add(a, b);
}

export fn __aeabi_dsub(a: u64, b: u64) u64 {
    return D.sub(a, b);
}

export fn __aeabi_drsub(a: u64, b: u64) u64 {
    return D.sub(b, a);
}

export fn __aeabi_dmul(a: u64, b: u64) u64 {
    return D.mul(a, b);
}

export fn __aeabi_ddiv(a: u64, b: u64) u64 {
    return D.div(a, b);
}

// 比较：成立是 1，不成立（含有 NaN）是 0
export fn __aeabi_dcmpeq(a: u64, b: u64) i32 {
    return if (D.compare(a, b, 1) == 0) 1 else 0;
}

export fn __aeabi_dcmplt(a: u64, b: u64) i32 {
    return if (D.compare(a, b, 1) < 0) 1 else 0;
}

export fn __aeabi_dcmple(a: u64, b: u64) i32 {
    return if (D.compare(a, b, 1) <= 0) 1 else 0;
}

export fn __aeabi_dcmpge(a: u64, b: u64) i32 {
    return if (D.compare(a, b, -1) >= 0) 1 else 0;
}

export fn __aeabi_dcmpgt(a: u64, b: u64) i32 {
    return if (D.compare(a, b, -1) > 0) 1 else 0;
}

export fn __aeabi_dcmpun(a: u64, b: u64) i32 {
    return if (D.unordered(a, b)) 1 else 0;
}

// 转成整数：向 0 截断（basalt 的 as 另外做饱和、NaN 是 0：LLVM 在调这些之前比好了）
export fn __aeabi_d2iz(a: u64) i32 {
    return D.to_int(i32, a);
}

export fn __aeabi_d2uiz(a: u64) u32 {
    return D.to_uint(u32, a);
}

export fn __aeabi_d2lz(a: u64) i64 {
    return D.to_int(i64, a);
}

export fn __aeabi_d2ulz(a: u64) u64 {
    return D.to_uint(u64, a);
}

export fn __aeabi_i2d(x: i32) u64 {
    return D.from_int(i32, x);
}

export fn __aeabi_ui2d(x: u32) u64 {
    return D.from_uint(u32, x, false);
}

export fn __aeabi_l2d(x: i64) u64 {
    return D.from_int(i64, x);
}

export fn __aeabi_ul2d(x: u64) u64 {
    return D.from_uint(u64, x, false);
}

// ---------------------------------------------------------------- 格式之间（半精度的参数、返回值在 32 位寄存器的低 16 位）

export fn __aeabi_f2d(a: u32) u64 {
    return D.extend(f32, a);
}

export fn __aeabi_d2f(a: u64) u32 {
    return D.trunc(f32, a);
}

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
