//! PowerPC 上 LLVM 调的 IEEE 四精度软件运算叫 __addkf3 这些（kf：同 libgcc 的 PowerPC 版；别的目标叫 __addtf3，soft_f128_abi.bsl）：
//! 目标是 powerpc64le、源码里有 f128 时和 soft_f128_abi 一起读进来，每个转给 tf 的那个

extern fn __addtf3(a: f128, b: f128) f128;
export fn __addkf3(a: f128, b: f128) f128 {
    return __addtf3(a, b);
}

extern fn __subtf3(a: f128, b: f128) f128;
export fn __subkf3(a: f128, b: f128) f128 {
    return __subtf3(a, b);
}

extern fn __multf3(a: f128, b: f128) f128;
export fn __mulkf3(a: f128, b: f128) f128 {
    return __multf3(a, b);
}

extern fn __divtf3(a: f128, b: f128) f128;
export fn __divkf3(a: f128, b: f128) f128 {
    return __divtf3(a, b);
}

extern fn __negtf2(a: f128) f128;
export fn __negkf2(a: f128) f128 {
    return __negtf2(a);
}

extern fn __powitf2(a: f128, b: i32) f128;
export fn __powikf2(a: f128, b: i32) f128 {
    return __powitf2(a, b);
}

extern fn __eqtf2(a: f128, b: f128) i32;
export fn __eqkf2(a: f128, b: f128) i32 {
    return __eqtf2(a, b);
}

extern fn __netf2(a: f128, b: f128) i32;
export fn __nekf2(a: f128, b: f128) i32 {
    return __netf2(a, b);
}

extern fn __lttf2(a: f128, b: f128) i32;
export fn __ltkf2(a: f128, b: f128) i32 {
    return __lttf2(a, b);
}

extern fn __letf2(a: f128, b: f128) i32;
export fn __lekf2(a: f128, b: f128) i32 {
    return __letf2(a, b);
}

extern fn __gttf2(a: f128, b: f128) i32;
export fn __gtkf2(a: f128, b: f128) i32 {
    return __gttf2(a, b);
}

extern fn __getf2(a: f128, b: f128) i32;
export fn __gekf2(a: f128, b: f128) i32 {
    return __getf2(a, b);
}

extern fn __unordtf2(a: f128, b: f128) i32;
export fn __unordkf2(a: f128, b: f128) i32 {
    return __unordtf2(a, b);
}

extern fn __extendhftf2(a: f16) f128;
export fn __extendhfkf2(a: f16) f128 {
    return __extendhftf2(a);
}

extern fn __extendsftf2(a: f32) f128;
export fn __extendsfkf2(a: f32) f128 {
    return __extendsftf2(a);
}

extern fn __extenddftf2(a: f64) f128;
export fn __extenddfkf2(a: f64) f128 {
    return __extenddftf2(a);
}

extern fn __trunctfhf2(a: f128) f16;
export fn __trunckfhf2(a: f128) f16 {
    return __trunctfhf2(a);
}

extern fn __trunctfbf2(a: f128) bf16;
export fn __trunckfbf2(a: f128) bf16 {
    return __trunctfbf2(a);
}

extern fn __trunctfsf2(a: f128) f32;
export fn __trunckfsf2(a: f128) f32 {
    return __trunctfsf2(a);
}

extern fn __trunctfdf2(a: f128) f64;
export fn __trunckfdf2(a: f128) f64 {
    return __trunctfdf2(a);
}

extern fn __fixtfsi(a: f128) i32;
export fn __fixkfsi(a: f128) i32 {
    return __fixtfsi(a);
}

extern fn __fixtfdi(a: f128) i64;
export fn __fixkfdi(a: f128) i64 {
    return __fixtfdi(a);
}

extern fn __fixtfti(a: f128) i128;
export fn __fixkfti(a: f128) i128 {
    return __fixtfti(a);
}

extern fn __fixunstfsi(a: f128) u32;
export fn __fixunskfsi(a: f128) u32 {
    return __fixunstfsi(a);
}

extern fn __fixunstfdi(a: f128) u64;
export fn __fixunskfdi(a: f128) u64 {
    return __fixunstfdi(a);
}

extern fn __fixunstfti(a: f128) u128;
export fn __fixunskfti(a: f128) u128 {
    return __fixunstfti(a);
}

extern fn __floatsitf(a: i32) f128;
export fn __floatsikf(a: i32) f128 {
    return __floatsitf(a);
}

extern fn __floatditf(a: i64) f128;
export fn __floatdikf(a: i64) f128 {
    return __floatditf(a);
}

extern fn __floattitf(a: i128) f128;
export fn __floattikf(a: i128) f128 {
    return __floattitf(a);
}

extern fn __floatunsitf(a: u32) f128;
export fn __floatunsikf(a: u32) f128 {
    return __floatunsitf(a);
}

extern fn __floatunditf(a: u64) f128;
export fn __floatundikf(a: u64) f128 {
    return __floatunditf(a);
}

extern fn __floatuntitf(a: u128) f128;
export fn __floatuntikf(a: u128) f128 {
    return __floatuntitf(a);
}
