//*
f128 的运算 LLVM 调的那些函数（名字、参数、返回值同 compiler-rt / libgcc），用 soft_f128 的实现导出。
只在 C 运行时不带它们的目标上读进来（aarch64 的 macOS、Windows，i686：platform.Target.soft_f128），而且源码里出现了 f128 时
（selfhost/load.bsl，同十进制读进 std.core.math.decimal 的做法）；别的目标上不读，免得盖掉系统自带的同名函数。
比较的几个返回 int（i32）：小于是 -1、等于是 0、大于是 1，有 NaN 时 le / lt / eq / ne 给 1、ge / gt 给 -1。
*//

import .soft_f128 as soft;

export fn __addtf3(a: f128, b: f128) f128 {
    return soft.add(a, b);
}

export fn __subtf3(a: f128, b: f128) f128 {
    return soft.sub(a, b);
}

export fn __multf3(a: f128, b: f128) f128 {
    return soft.mul(a, b);
}

export fn __divtf3(a: f128, b: f128) f128 {
    return soft.div(a, b);
}

export fn __negtf2(a: f128) f128 {
    return soft.from_rep(soft.rep(a) ^ ((1 as u128) << 127));
}

export fn __powitf2(a: f128, b: i32) f128 {
    return soft.powi(a, b);
}

export fn __eqtf2(a: f128, b: f128) i32 {
    return soft.compare(a, b, 1);
}

export fn __netf2(a: f128, b: f128) i32 {
    return soft.compare(a, b, 1);
}

export fn __lttf2(a: f128, b: f128) i32 {
    return soft.compare(a, b, 1);
}

export fn __letf2(a: f128, b: f128) i32 {
    return soft.compare(a, b, 1);
}

export fn __gttf2(a: f128, b: f128) i32 {
    return soft.compare(a, b, -1);
}

export fn __getf2(a: f128, b: f128) i32 {
    return soft.compare(a, b, -1);
}

export fn __unordtf2(a: f128, b: f128) i32 {
    return if (soft.unordered(a, b)) 1 else 0;
}

export fn __extendhftf2(a: f16) f128 {
    return soft.extend(#bit_cast(u16, a) as u64, 10, 5);
}

export fn __extendsftf2(a: f32) f128 {
    return soft.extend(#bit_cast(u32, a) as u64, 23, 8);
}

export fn __extenddftf2(a: f64) f128 {
    return soft.extend(#bit_cast(u64, a), 52, 11);
}

export fn __trunctfhf2(a: f128) f16 {
    return #bit_cast(f16, #trunc(u16, soft.trunc(a, 10, 5)));
}

export fn __trunctfbf2(a: f128) bf16 {
    return #bit_cast(bf16, #trunc(u16, soft.trunc(a, 7, 8)));
}

export fn __trunctfsf2(a: f128) f32 {
    return #bit_cast(f32, #trunc(u32, soft.trunc(a, 23, 8)));
}

export fn __trunctfdf2(a: f128) f64 {
    return #bit_cast(f64, soft.trunc(a, 52, 11));
}

export fn __fixtfsi(a: f128) i32 {
    return #trunc(i32, soft.to_int(a, 32));
}

export fn __fixtfdi(a: f128) i64 {
    return #trunc(i64, soft.to_int(a, 64));
}

export fn __fixtfti(a: f128) i128 {
    return soft.to_int(a, 128);
}

export fn __fixunstfsi(a: f128) u32 {
    return #trunc(u32, soft.to_uint(a, 32));
}

export fn __fixunstfdi(a: f128) u64 {
    return #trunc(u64, soft.to_uint(a, 64));
}

export fn __fixunstfti(a: f128) u128 {
    return soft.to_uint(a, 128);
}

export fn __floatsitf(a: i32) f128 {
    return soft.from_int(a as i128);
}

export fn __floatditf(a: i64) f128 {
    return soft.from_int(a as i128);
}

// 128 位整数的参数按两个 u64 收：LLVM 调这几个时按值传 i128（i686 上是栈上的 4 个字，aarch64 上是一对寄存器），
// 两个 u64 占的位置一样；写成 i128 的话 i686 的 C 调用约定照 _BitInt(128) 当地址收，对不上（i386 上 C 没有 __int128，libgcc 也没有这几个）
export fn __floattitf(lo: u64, hi: u64) f128 {
    return soft.from_int(#bit_cast(i128, ((hi as u128) << 64) | (lo as u128)));
}

export fn __floatunsitf(a: u32) f128 {
    return soft.from_uint(a as u128, false);
}

export fn __floatunditf(a: u64) f128 {
    return soft.from_uint(a as u128, false);
}

export fn __floatuntitf(lo: u64, hi: u64) f128 { // 同 __floattitf
    return soft.from_uint(((hi as u128) << 64) | (lo as u128), false);
}
