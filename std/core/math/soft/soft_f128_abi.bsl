//*
f128 的运算 LLVM 调的那些函数（名字、参数、返回值同 compiler-rt / libgcc），用 soft_float 的 Soft(f128) 导出。
只在 C 运行时不带它们的目标上读进来（aarch64 的 macOS、Windows，i686：platform.Target.soft_f128），而且源码里出现了 f128 时
（selfhost/front/load/runtime.bsl，同十进制读进 std.core.math.decimal 的做法）；别的目标上不读，免得盖掉系统自带的同名函数。
比较的几个返回 int（i32）：小于是 -1、等于是 0、大于是 1，有 NaN 时 le / lt / eq / ne 给 1、ge / gt 给 -1。
*//

import .soft_float.{Soft};

const S = Soft(f128);

export fn __addtf3(a: f128, b: f128) f128 {
    return S.from_rep(S.add(S.rep(a), S.rep(b)));
}

export fn __subtf3(a: f128, b: f128) f128 {
    return S.from_rep(S.sub(S.rep(a), S.rep(b)));
}

export fn __multf3(a: f128, b: f128) f128 {
    return S.from_rep(S.mul(S.rep(a), S.rep(b)));
}

export fn __divtf3(a: f128, b: f128) f128 {
    return S.from_rep(S.div(S.rep(a), S.rep(b)));
}

export fn __negtf2(a: f128) f128 {
    return S.from_rep(S.neg(S.rep(a)));
}

export fn __powitf2(a: f128, b: i32) f128 {
    return S.from_rep(S.powi(S.rep(a), b));
}

export fn __eqtf2(a: f128, b: f128) i32 {
    return S.compare(S.rep(a), S.rep(b), 1);
}

export fn __netf2(a: f128, b: f128) i32 {
    return S.compare(S.rep(a), S.rep(b), 1);
}

export fn __lttf2(a: f128, b: f128) i32 {
    return S.compare(S.rep(a), S.rep(b), 1);
}

export fn __letf2(a: f128, b: f128) i32 {
    return S.compare(S.rep(a), S.rep(b), 1);
}

export fn __gttf2(a: f128, b: f128) i32 {
    return S.compare(S.rep(a), S.rep(b), -1);
}

export fn __getf2(a: f128, b: f128) i32 {
    return S.compare(S.rep(a), S.rep(b), -1);
}

export fn __unordtf2(a: f128, b: f128) i32 {
    return if (S.unordered(S.rep(a), S.rep(b))) 1 else 0;
}

export fn __extendhftf2(a: f16) f128 {
    return S.from_rep(S.extend(f16, #bit_cast(u16, a)));
}

export fn __extendsftf2(a: f32) f128 {
    return S.from_rep(S.extend(f32, #bit_cast(u32, a)));
}

export fn __extenddftf2(a: f64) f128 {
    return S.from_rep(S.extend(f64, #bit_cast(u64, a)));
}

export fn __trunctfhf2(a: f128) f16 {
    return #bit_cast(f16, S.trunc(f16, S.rep(a)));
}

export fn __trunctfbf2(a: f128) bf16 {
    return #bit_cast(bf16, S.trunc(bf16, S.rep(a)));
}

export fn __trunctfsf2(a: f128) f32 {
    return #bit_cast(f32, S.trunc(f32, S.rep(a)));
}

export fn __trunctfdf2(a: f128) f64 {
    return #bit_cast(f64, S.trunc(f64, S.rep(a)));
}

export fn __fixtfsi(a: f128) i32 {
    return S.to_int(i32, S.rep(a));
}

export fn __fixtfdi(a: f128) i64 {
    return S.to_int(i64, S.rep(a));
}

export fn __fixtfti(a: f128) i128 {
    return S.to_int(i128, S.rep(a));
}

export fn __fixunstfsi(a: f128) u32 {
    return S.to_uint(u32, S.rep(a));
}

export fn __fixunstfdi(a: f128) u64 {
    return S.to_uint(u64, S.rep(a));
}

export fn __fixunstfti(a: f128) u128 {
    return S.to_uint(u128, S.rep(a));
}

export fn __floatsitf(a: i32) f128 {
    return S.from_rep(S.from_int(i32, a));
}

export fn __floatditf(a: i64) f128 {
    return S.from_rep(S.from_int(i64, a));
}

export fn __floattitf(a: i128) f128 {
    return S.from_rep(S.from_int(i128, a));
}

export fn __floatunsitf(a: u32) f128 {
    return S.from_rep(S.from_uint(u32, a, false));
}

export fn __floatunditf(a: u64) f128 {
    return S.from_rep(S.from_uint(u64, a, false));
}

export fn __floatuntitf(a: u128) f128 {
    return S.from_rep(S.from_uint(u128, a, false));
}
