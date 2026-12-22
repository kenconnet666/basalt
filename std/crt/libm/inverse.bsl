//! 反三角函数（atan、asin、acos、atan2，f64 和 f32）：照 musl / fdlibm（MIT）。atan 按 0.5、1、1.5、∞ 四个点分段加多项式，
//! asin、acos 在 |x| < 0.5 用有理逼近、其余经 √((1-|x|)/2) 换过去，atan2 按象限和两个参数的大小比分情况再调 atan。
//! 误差在 1 ulp 以内（vectors.bsl 和 mpmath 对照）。说明见 trig.bsl 开头。

export fn atan(x: f64) f64 {
    return atan64(x);
}

export fn atanf(x: f32) f32 {
    return atan32(x);
}

export fn asin(x: f64) f64 {
    return asin64(x);
}

export fn asinf(x: f32) f32 {
    return asin32(x);
}

export fn acos(x: f64) f64 {
    return acos64(x);
}

export fn acosf(x: f32) f32 {
    return acos32(x);
}

export fn atan2(y: f64, x: f64) f64 {
    return atan2_64(y, x);
}

export fn atan2f(y: f32, x: f32) f32 {
    return atan2_32(y, x);
}

const nan64 = #bit_cast(f64, 0x7ff8000000000000 as u64);
const nan32 = #bit_cast(f32, 0x7fc00000 as u32);

// ---------------------------------------------------------------- atan

const atanhi64 = [4]f64{
    4.63647609000806093515e-01, 7.85398163397448278999e-01, 9.82793723247329054082e-01, 1.57079632679489655800e+00
};
const atanlo64 = [4]f64{
    2.26987774529616870924e-17, 3.06161699786838301793e-17, 1.39033110312309984516e-17, 6.12323399573676603587e-17
};
const at64 = [11]f64{
    3.33333333333329318027e-01, -1.99999999998764832476e-01, 1.42857142725034663711e-01, -1.11111104054623557880e-01,
    9.09088713343650656196e-02, -7.69187620504482999495e-02, 6.66107313738753120669e-02, -5.83357013379057348645e-02,
    4.97687799461593236017e-02, -3.65315727442169155270e-02, 1.62858201153657823623e-02,
};

pub fn atan64(x: f64) f64 {
    const bits = #bit_cast(u64, x);
    const ix = (bits >> 32) as u32 & 0x7fffffff;
    const negative = bits >> 63 != 0;
    if (ix >= 0x44100000) { // |x| >= 2^66
        if (x != x) return x;
        return if (negative) -atanhi64[3] else atanhi64[3];
    }
    var t = x;
    var id: i32 = -1;
    if (ix < 0x3fdc0000) { // |x| < 0.4375
        if (ix < 0x3e400000) return x; // |x| < 2^-27
    } else {
        t = #abs(x);
        if (ix < 0x3ff30000) { // |x| < 1.1875
            if (ix < 0x3fe60000) { // 7/16 <= |x| < 11/16
                id = 0;
                t = (2.0 * t - 1.0) / (2.0 + t);
            } else { // 11/16 <= |x| < 19/16
                id = 1;
                t = (t - 1.0) / (t + 1.0);
            }
        } else if (ix < 0x40038000) { // |x| < 2.4375
            id = 2;
            t = (t - 1.5) / (1.0 + 1.5 * t);
        } else { // 2.4375 <= |x| < 2^66
            id = 3;
            t = -1.0 / t;
        }
    }
    const z = t * t;
    const w = z * z;
    const a = &at64;
    const s1 = z * (a[0] + w * (a[2] + w * (a[4] + w * (a[6] + w * (a[8] + w * a[10])))));
    const s2 = w * (a[1] + w * (a[3] + w * (a[5] + w * (a[7] + w * a[9]))));
    if (id < 0) return t - t * (s1 + s2);
    const k = id as usize;
    const r = atanhi64[k] - (t * (s1 + s2) - atanlo64[k] - t);
    return if (negative) -r else r;
}

const atanhi32 = [4]f32{ 4.6364760399e-01, 7.8539812565e-01, 9.8279368877e-01, 1.5707962513e+00 };
const atanlo32 = [4]f32{ 5.0121582440e-09, 3.7748947079e-08, 3.4473217170e-08, 7.5497894159e-08 };
const at32 = [5]f32{ 3.3333328366e-01, -1.9999158382e-01, 1.4253635705e-01, -1.0648017377e-01, 6.1687607318e-02 };

pub fn atan32(x: f32) f32 {
    const bits = #bit_cast(u32, x);
    const ix = bits & 0x7fffffff;
    const negative = bits >> 31 != 0;
    if (ix >= 0x4c800000) { // |x| >= 2^26
        if (x != x) return x;
        return if (negative) -atanhi32[3] else atanhi32[3];
    }
    var t = x;
    var id: i32 = -1;
    if (ix < 0x3ee00000) { // |x| < 0.4375
        if (ix < 0x39800000) return x; // |x| < 2^-12
    } else {
        t = #abs(x);
        if (ix < 0x3f980000) {
            if (ix < 0x3f300000) {
                id = 0;
                t = (2.0 * t - 1.0) / (2.0 + t);
            } else {
                id = 1;
                t = (t - 1.0) / (t + 1.0);
            }
        } else if (ix < 0x401c0000) {
            id = 2;
            t = (t - 1.5) / (1.0 + 1.5 * t);
        } else {
            id = 3;
            t = -1.0 / t;
        }
    }
    const z = t * t;
    const w = z * z;
    const a = &at32;
    const s1 = z * (a[0] + w * (a[2] + w * a[4]));
    const s2 = w * (a[1] + w * a[3]);
    if (id < 0) return t - t * (s1 + s2);
    const k = id as usize;
    const r = atanhi32[k] - ((t * (s1 + s2) - atanlo32[k]) - t);
    return if (negative) -r else r;
}

// ---------------------------------------------------------------- asin、acos

const pio2_hi = 1.57079632679489655800e+00;
const pio2_lo = 6.12323399573676603587e-17;

// asin(x) = x + x·R(x²)，|x| < 0.5
fn r64(z: f64) f64 {
    const ps0 = 1.66666666666666657415e-01;
    const ps1 = -3.25565818622400915405e-01;
    const ps2 = 2.01212532134862925881e-01;
    const ps3 = -4.00555345006794114027e-02;
    const ps4 = 7.91534994289814532176e-04;
    const ps5 = 3.47933107596021167570e-05;
    const qs1 = -2.40339491173441421878e+00;
    const qs2 = 2.02094576023350569471e+00;
    const qs3 = -6.88283971605453293030e-01;
    const qs4 = 7.70381505559019352791e-02;
    const p = z * (ps0 + z * (ps1 + z * (ps2 + z * (ps3 + z * (ps4 + z * ps5)))));
    const q = 1.0 + z * (qs1 + z * (qs2 + z * (qs3 + z * qs4)));
    return p / q;
}

pub fn asin64(x: f64) f64 {
    const bits = #bit_cast(u64, x);
    const hx = (bits >> 32) as u32;
    const ix = hx & 0x7fffffff;
    if (ix >= 0x3ff00000) { // |x| >= 1
        if (((ix - 0x3ff00000) | #trunc(u32, bits)) == 0) return x * pio2_hi; // ±1
        return nan64;
    }
    if (ix < 0x3fe00000) { // |x| < 0.5
        if (ix < 0x3e500000 and ix >= 0x00100000) return x; // 2^-1022 <= |x| < 2^-26
        return x + x * r64(x * x);
    }
    const z = (1.0 - #abs(x)) * 0.5;
    const s = #sqrt(z);
    const r = r64(z);
    var y: f64 = 0.0;
    if (ix >= 0x3fef3333) { // |x| > 0.975
        y = pio2_hi - (2.0 * (s + s * r) - pio2_lo);
    } else {
        // f + c = √z，f 只留高 32 位
        const f = #bit_cast(f64, #bit_cast(u64, s) & 0xffffffff00000000);
        const c = (z - f * f) / (s + f);
        y = 0.5 * pio2_hi - (2.0 * s * r - (pio2_lo - 2.0 * c) - (0.5 * pio2_hi - 2.0 * f));
    }
    return if (hx >> 31 != 0) -y else y;
}

pub fn acos64(x: f64) f64 {
    const bits = #bit_cast(u64, x);
    const hx = (bits >> 32) as u32;
    const ix = hx & 0x7fffffff;
    if (ix >= 0x3ff00000) { // |x| >= 1
        if (((ix - 0x3ff00000) | #trunc(u32, bits)) == 0) return if (hx >> 31 != 0) 2.0 * pio2_hi else 0.0; // ±1
        return nan64;
    }
    if (ix < 0x3fe00000) { // |x| < 0.5
        if (ix <= 0x3c600000) return pio2_hi; // |x| < 2^-57
        return pio2_hi - (x - (pio2_lo - x * r64(x * x)));
    }
    if (hx >> 31 != 0) { // x < -0.5
        const z = (1.0 + x) * 0.5;
        const s = #sqrt(z);
        const w = r64(z) * s - pio2_lo;
        return 2.0 * (pio2_hi - (s + w));
    }
    // x > 0.5
    const z = (1.0 - x) * 0.5;
    const s = #sqrt(z);
    const df = #bit_cast(f64, #bit_cast(u64, s) & 0xffffffff00000000);
    const c = (z - df * df) / (s + df);
    const w = r64(z) * s + c;
    return 2.0 * (df + w);
}

fn r32(z: f32) f32 {
    const ps0: f32 = 1.6666586697e-01;
    const ps1: f32 = -4.2743422091e-02;
    const ps2: f32 = -8.6563630030e-03;
    const qs1: f32 = -7.0662963390e-01;
    const p = z * (ps0 + z * (ps1 + z * ps2));
    const q = 1.0 + z * qs1;
    return p / q;
}

pub fn asin32(x: f32) f32 {
    const pio2 = 1.570796326794896558e+00;
    const hx = #bit_cast(u32, x);
    const ix = hx & 0x7fffffff;
    if (ix >= 0x3f800000) { // |x| >= 1
        if (ix == 0x3f800000) return ((x as f64) * pio2) as f32;
        return nan32;
    }
    if (ix < 0x3f000000) { // |x| < 0.5
        if (ix < 0x39800000 and ix >= 0x00800000) return x; // 2^-126 <= |x| < 2^-12
        return x + x * r32(x * x);
    }
    const z = (1.0 - #abs(x)) * 0.5;
    const s = #sqrt(z as f64);
    const y = (pio2 - 2.0 * (s + s * (r32(z) as f64))) as f32;
    return if (hx >> 31 != 0) -y else y;
}

pub fn acos32(x: f32) f32 {
    const pio2_hi32: f32 = 1.5707962513e+00;
    const pio2_lo32: f32 = 7.5497894159e-08;
    const hx = #bit_cast(u32, x);
    const ix = hx & 0x7fffffff;
    if (ix >= 0x3f800000) { // |x| >= 1
        if (ix == 0x3f800000) return if (hx >> 31 != 0) 2.0 * pio2_hi32 else 0.0;
        return nan32;
    }
    if (ix < 0x3f000000) { // |x| < 0.5
        if (ix <= 0x32800000) return pio2_hi32; // |x| < 2^-26
        return pio2_hi32 - (x - (pio2_lo32 - x * r32(x * x)));
    }
    if (hx >> 31 != 0) { // x < -0.5
        const z = (1.0 + x) * 0.5;
        const s = #sqrt(z);
        const w = r32(z) * s - pio2_lo32;
        return 2.0 * (pio2_hi32 - (s + w));
    }
    const z = (1.0 - x) * 0.5;
    const s = #sqrt(z);
    const df = #bit_cast(f32, #bit_cast(u32, s) & 0xfffff000);
    const c = (z - df * df) / (s + df);
    const w = r32(z) * s + c;
    return 2.0 * (df + w);
}

// ---------------------------------------------------------------- atan2：m = 2·(x 是负的) + (y 是负的)

pub fn atan2_64(y: f64, x: f64) f64 {
    const pi = 3.1415926535897931160e+00;
    const pi_lo = 1.2246467991473531772e-16;
    if (x != x or y != y) return x + y;
    const bx = #bit_cast(u64, x);
    const by = #bit_cast(u64, y);
    var ix = (bx >> 32) as u32;
    const lx = #trunc(u32, bx);
    var iy = (by >> 32) as u32;
    const ly = #trunc(u32, by);
    if (((ix -% 0x3ff00000) | lx) == 0) return atan64(y); // x == 1
    const m = ((iy >> 31) & 1) | ((ix >> 30) & 2);
    ix &= 0x7fffffff;
    iy &= 0x7fffffff;
    if ((iy | ly) == 0) { // y == ±0
        return switch (m) {
            0, 1 => y,
            2 => pi,
            else => -pi,
        };
    }
    if ((ix | lx) == 0) return if (m & 1 != 0) -pi / 2.0 else pi / 2.0; // x == ±0
    if (ix == 0x7ff00000) { // x 是无穷
        if (iy == 0x7ff00000) {
            return switch (m) {
                0 => pi / 4.0,
                1 => -pi / 4.0,
                2 => 3.0 * pi / 4.0,
                else => -3.0 * pi / 4.0,
            };
        }
        return switch (m) {
            0 => 0.0,
            1 => -0.0,
            2 => pi,
            else => -pi,
        };
    }
    if (ix + (64 << 20) < iy or iy == 0x7ff00000) return if (m & 1 != 0) -pi / 2.0 else pi / 2.0; // |y/x| > 2^64
    const z = if (m & 2 != 0 and iy + (64 << 20) < ix) 0.0 else atan64(#abs(y / x)); // x < 0 且 |y/x| < 2^-64：0
    return switch (m) {
        0 => z,
        1 => -z,
        2 => pi - (z - pi_lo),
        else => (z - pi_lo) - pi,
    };
}

pub fn atan2_32(y: f32, x: f32) f32 {
    const pi: f32 = 3.1415927410e+00;
    const pi_lo: f32 = -8.7422776573e-08;
    if (x != x or y != y) return x + y;
    var ix = #bit_cast(u32, x);
    var iy = #bit_cast(u32, y);
    if (ix == 0x3f800000) return atan32(y); // x == 1
    const m = ((iy >> 31) & 1) | ((ix >> 30) & 2);
    ix &= 0x7fffffff;
    iy &= 0x7fffffff;
    if (iy == 0) {
        return switch (m) {
            0, 1 => y,
            2 => pi,
            else => -pi,
        };
    }
    if (ix == 0) return if (m & 1 != 0) -pi / 2.0 else pi / 2.0;
    if (ix == 0x7f800000) {
        if (iy == 0x7f800000) {
            return switch (m) {
                0 => pi / 4.0,
                1 => -pi / 4.0,
                2 => 3.0 * pi / 4.0,
                else => -3.0 * pi / 4.0,
            };
        }
        return switch (m) {
            0 => 0.0,
            1 => -0.0,
            2 => pi,
            else => -pi,
        };
    }
    if (ix + (26 << 23) < iy or iy == 0x7f800000) return if (m & 1 != 0) -pi / 2.0 else pi / 2.0; // |y/x| > 2^26
    const z = if (m & 2 != 0 and iy + (26 << 23) < ix) 0.0 else atan32(#abs(y / x)); // |y/x| < 2^-26
    return switch (m) {
        0 => z,
        1 => -z,
        2 => pi - (z - pi_lo),
        else => (z - pi_lo) - pi,
    };
}

// ---------------------------------------------------------------- 测试

import .vectors; // 单独读进来（运行时的模块）时看不见同一个文件夹的名字：显式导入
import .trig.{check64, check32, near, near32};

test "反三角函数：和 mpmath 算的正确舍入的结果差不过 1 ulp" {
    try check64(atan64, &vectors.atan_f64);
    try check64(asin64, &vectors.asin_f64);
    try check64(acos64, &vectors.acos_f64);
    try check32(atan32, &vectors.atan_f32);
    try check32(asin32, &vectors.asin_f32);
    try check32(acos32, &vectors.acos_f32);
    for c in vectors.atan2_f64 {
        const y = #bit_cast(f64, c[0]);
        const x = #bit_cast(f64, c[1]);
        const want = #bit_cast(f64, c[2]);
        const got = atan2_64(y, x);
        try #expect(near(got, want, 1));
    }
    for c in vectors.atan2_f32 {
        const y = #bit_cast(f32, c[0]);
        const x = #bit_cast(f32, c[1]);
        const want = #bit_cast(f32, c[2]);
        const got = atan2_32(y, x);
        try #expect(near32(got, want));
    }
}

test "反三角函数：特殊值" {
    try #expect(asin64(1.0) == pio2_hi and acos64(1.0) == 0.0 and acos64(-1.0) == 2.0 * pio2_hi);
    try #expect(asin64(2.0) != asin64(2.0) and acos32(-1.5) != acos32(-1.5));
    try #expect(atan2_64(0.0, -1.0) == 3.1415926535897931160 and atan2_64(-0.0, 1.0) == -0.0);
    try #expect(atan2_64(1.0, 0.0) == pio2_hi and atan64(0.0) == 0.0);
}
