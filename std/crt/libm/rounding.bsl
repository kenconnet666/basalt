//! 取整和余数（floor、ceil、trunc、round、rint、fmod，f64 和 f32）：都是按位做的，结果精确；还有 fmin / fmax。
//! 不能用 #floor 这些内建：没有 SSE4.1 的 x86（--cpu=x86-64）上 LLVM 把它们换成调这里的函数。fmod 照 musl 的 fmod.c（MIT）：
//! 尾数对齐以后一位一位减。说明见 trig.bsl 开头。

export fn floor(x: f64) f64 {
    return floor64(x);
}

export fn ceil(x: f64) f64 {
    return ceil64(x);
}

export fn trunc(x: f64) f64 {
    return trunc64(x);
}

export fn round(x: f64) f64 {
    return round64(x);
}

export fn rint(x: f64) f64 {
    return round_even64(x);
}

export fn rintf(x: f32) f32 {
    return round_even64(x as f64) as f32;
}

export fn floorf(x: f32) f32 {
    return floor64(x as f64) as f32; // 结果是 f32 的整数，换回去精确
}

export fn ceilf(x: f32) f32 {
    return ceil64(x as f64) as f32;
}

export fn truncf(x: f32) f32 {
    return trunc64(x as f64) as f32;
}

export fn roundf(x: f32) f32 {
    return round64(x as f64) as f32;
}

export fn fmod(x: f64, y: f64) f64 {
    return fmod64(x, y);
}

export fn fmodf(x: f32, y: f32) f32 {
    return fmod32(x, y);
}

// C99 的 fmin / fmax（照 musl 的 fmin.c / fmax.c）：一边是 NaN 取另一边；符号不同（±0 这些）按符号挑。
// 不能用 #min / #max：没有浮点 min / max 指令的目标（mips64、s390x、wasm……）上 LLVM 把它们（连同浮点向量的 #reduce_min / #reduce_max）换成调这里
export fn fmax(x: f64, y: f64) f64 {
    if (x != x) return y;
    if (y != y) return x;
    if (negative64(x) != negative64(y)) return if (negative64(x)) y else x;
    return if (x < y) y else x;
}

export fn fmin(x: f64, y: f64) f64 {
    if (x != x) return y;
    if (y != y) return x;
    if (negative64(x) != negative64(y)) return if (negative64(x)) x else y;
    return if (x < y) x else y;
}

export fn fmaxf(x: f32, y: f32) f32 {
    if (x != x) return y;
    if (y != y) return x;
    if (negative32(x) != negative32(y)) return if (negative32(x)) y else x;
    return if (x < y) y else x;
}

export fn fminf(x: f32, y: f32) f32 {
    if (x != x) return y;
    if (y != y) return x;
    if (negative32(x) != negative32(y)) return if (negative32(x)) x else y;
    return if (x < y) x else y;
}

fn negative64(x: f64) bool {
    return #bit_cast(u64, x) >> 63 != 0;
}

fn negative32(x: f32) bool {
    return #bit_cast(u32, x) >> 31 != 0;
}

// 去掉小数部分（向 0）：指数够大的本来就是整数；|x| < 1 的是带符号的 0
pub fn trunc64(x: f64) f64 {
    const bits = #bit_cast(u64, x);
    const e = ((bits >> 52) & 0x7ff) as i32 - 0x3ff;
    if (e >= 52) return x; // 整数、无穷、NaN
    if (e < 0) return #bit_cast(f64, bits & 0x8000000000000000);
    const m = ~(0 as u64) >> ((12 + e) as u6);
    if (bits & m == 0) return x;
    return #bit_cast(f64, bits & ~m);
}

pub fn floor64(x: f64) f64 {
    const t = trunc64(x);
    return if (x < 0.0 and t != x) t - 1.0 else t;
}

pub fn ceil64(x: f64) f64 {
    const t = trunc64(x);
    return if (x > 0.0 and t != x) t + 1.0 else t;
}

// 四舍五入，正中间的离 0 远（C 的 round）；x - t 是精确的
pub fn round64(x: f64) f64 {
    const t = trunc64(x);
    if (#abs(x - t) >= 0.5) return if (x < 0.0) t - 1.0 else t + 1.0;
    return t;
}

// 正中间的取偶数（C 的 rint：没人改过舍入方式）
pub fn round_even64(x: f64) f64 {
    const t = trunc64(x);
    const off = #abs(x - t);
    if (off < 0.5 or (off == 0.5 and trunc64(t * 0.5) == t * 0.5)) return t;
    return if (x < 0.0) t - 1.0 else t + 1.0;
}

pub fn fmod64(x: f64, y: f64) f64 {
    var ux = #bit_cast(u64, x);
    var uy = #bit_cast(u64, y);
    var ex = ((ux >> 52) & 0x7ff) as i32;
    var ey = ((uy >> 52) & 0x7ff) as i32;
    const sx = ux >> 63;
    if (uy << 1 == 0 or y != y or ex == 0x7ff) return (x * y) / (x * y); // y 是 0 或 NaN、x 是无穷或 NaN：NaN
    if (ux << 1 <= uy << 1) {
        if (ux << 1 == uy << 1) return 0.0 * x;
        return x; // |x| < |y|
    }
    // 尾数补上隐含的 1（次正规数先化成正规的）
    if (ex == 0) {
        var i = ux << 12;
        while (i >> 63 == 0) : (i <<= 1) ex -= 1;
        ux <<= (-ex + 1) as u6;
    } else {
        ux &= ~(0 as u64) >> 12;
        ux |= 1 << 52;
    }
    if (ey == 0) {
        var i = uy << 12;
        while (i >> 63 == 0) : (i <<= 1) ey -= 1;
        uy <<= (-ey + 1) as u6;
    } else {
        uy &= ~(0 as u64) >> 12;
        uy |= 1 << 52;
    }
    while (ex > ey) : (ex -= 1) {
        const i = ux -% uy;
        if (i >> 63 == 0) {
            if (i == 0) return 0.0 * x;
            ux = i;
        }
        ux <<= 1;
    }
    const i = ux -% uy;
    if (i >> 63 == 0) {
        if (i == 0) return 0.0 * x;
        ux = i;
    }
    while (ux >> 52 == 0) : (ux <<= 1) ex -= 1;
    // 放回指数（次正规的结果右移）
    if (ex > 0) {
        ux -= 1 << 52;
        ux |= (ex as u64) << 52;
    } else {
        ux >>= (-ex + 1) as u6;
    }
    return #bit_cast(f64, ux | (sx << 63));
}

pub fn fmod32(x: f32, y: f32) f32 {
    var ux = #bit_cast(u32, x);
    var uy = #bit_cast(u32, y);
    var ex = ((ux >> 23) & 0xff) as i32;
    var ey = ((uy >> 23) & 0xff) as i32;
    const sx = ux & 0x80000000;
    if (uy << 1 == 0 or y != y or ex == 0xff) return (x * y) / (x * y);
    if (ux << 1 <= uy << 1) {
        if (ux << 1 == uy << 1) return 0.0 * x;
        return x;
    }
    if (ex == 0) {
        var i = ux << 9;
        while (i >> 31 == 0) : (i <<= 1) ex -= 1;
        ux <<= (-ex + 1) as u5;
    } else {
        ux &= ~(0 as u32) >> 9;
        ux |= 1 << 23;
    }
    if (ey == 0) {
        var i = uy << 9;
        while (i >> 31 == 0) : (i <<= 1) ey -= 1;
        uy <<= (-ey + 1) as u5;
    } else {
        uy &= ~(0 as u32) >> 9;
        uy |= 1 << 23;
    }
    while (ex > ey) : (ex -= 1) {
        const i = ux -% uy;
        if (i >> 31 == 0) {
            if (i == 0) return 0.0 * x;
            ux = i;
        }
        ux <<= 1;
    }
    const i = ux -% uy;
    if (i >> 31 == 0) {
        if (i == 0) return 0.0 * x;
        ux = i;
    }
    while (ux >> 23 == 0) : (ux <<= 1) ex -= 1;
    if (ex > 0) {
        ux -= 1 << 23;
        ux |= (ex as u32) << 23;
    } else {
        ux >>= (-ex + 1) as u5;
    }
    return #bit_cast(f32, ux | sx);
}

// ---------------------------------------------------------------- 测试

import .vectors; // 单独读进来（运行时的模块）时看不见同一个文件夹的名字：显式导入

test "取整：正负、正中间、很大的、次正规数、0 的符号" {
    try #expect(floor64(2.5) == 2.0
        and floor64(-2.5) == -3.0
        and floor64(-0.0) == 0.0
        and #bit_cast(u64, floor64(-0.0)) >> 63 == 1);
    try #expect(ceil64(2.1) == 3.0 and ceil64(-2.9) == -2.0 and #bit_cast(u64, ceil64(-0.5)) >> 63 == 1);
    try #expect(trunc64(-7.9) == -7.0 and trunc64(1e300) == 1e300 and trunc64(5e-324) == 0.0);
    try #expect(round64(2.5) == 3.0
        and round64(-2.5) == -3.0
        and round64(2.4999999999999996) == 2.0
        and round64(0.49999999999999994) == 0.0);
    try #expect(floorf(-1.5) == -2.0 and ceilf(1.25) == 2.0 and truncf(-0.75) == 0.0 and roundf(0.5) == 1.0);
    try #expect(floor64(4503599627370495.5) == 4503599627370495.0
        and ceil64(-4503599627370495.5) == -4503599627370495.0);
}

test "余数：和 mpmath 算的一样（精确），符号跟着 x" {
    for c in vectors.fmod_f64 {
        const x = #bit_cast(f64, c[0]);
        const y = #bit_cast(f64, c[1]);
        const want = #bit_cast(f64, c[2]);
        const got = fmod64(x, y);
        try #expect(#bit_cast(u64, got) == #bit_cast(u64, want));
    }
    for c in vectors.fmod_f32 {
        const x = #bit_cast(f32, c[0]);
        const y = #bit_cast(f32, c[1]);
        const want = #bit_cast(f32, c[2]);
        const got = fmod32(x, y);
        try #expect(#bit_cast(u32, got) == #bit_cast(u32, want));
    }
    try #expect(fmod64(5.5, 2.0) == 1.5 and fmod64(-5.5, 2.0) == -1.5 and fmod64(1.0, 0.0) != fmod64(1.0, 0.0));
}

test "fmin / fmax：NaN 取另一边、±0 按符号、一般的按大小" {
    const nan = #bit_cast(f64, 0x7ff8000000000000 as u64);
    try #expect(fmax(nan, 1.5) == 1.5 and fmax(2.0, nan) == 2.0 and fmin(nan, -3.0) == -3.0);
    try #expect(negative64(fmin(0.0, -0.0)) and !negative64(fmax(-0.0, 0.0)));
    try #expect(fmax(1.0, 2.0) == 2.0
        and fmin(1.0, 2.0) == 1.0
        and fmaxf(-1.0, -2.0) == -1.0
        and fminf(-1.0, -2.0) == -2.0);
    const nanf = #bit_cast(f32, 0x7fc00000 as u32);
    try #expect(fmaxf(nanf, 0.5) == 0.5 and fminf(0.25, nanf) == 0.25);
    try #expect(negative32(fminf(-0.0, 0.0)) and !negative32(fmaxf(0.0, -0.0)));
}
