//! 三角函数（sin、cos、tan，f64 和 f32）：照 musl（MIT，Zig 的 compiler_rt 的移植）——fdlibm 的多项式核和 π/2 的约化，
//! 大的参数（|x| 过了 2^20·π/2）按 Payne–Hanek 用 2/π 的二进制展开约化。误差在 1 ulp 以内；浮点异常的标志不管（basalt 不读它们）。
//! 这个文件夹是不链 C 库时的数学函数（toolchain.md 第 3 节的 ④）：导出 C 的名字（LLVM 把 #sin 这些换成调它们），
//! 宿主运行时的模块（load 单独读进来、带 no-builtins：循环和运算不会又换成调这些函数）。

// ---------------------------------------------------------------- 导出

export fn sin(x: f64) f64 {
    return sin64(x);
}

export fn cos(x: f64) f64 {
    return cos64(x);
}

export fn tan(x: f64) f64 {
    return tan64(x);
}

// LLVM 在 Linux 上把同一个数的 sin、cos 合成 sincos（GNU 的扩展）
export fn sincos(x: f64, s: *f64, c: *f64) void {
    s.* = sin(x);
    c.* = cos(x);
}

export fn sincosf(x: f32, s: *f32, c: *f32) void {
    s.* = sinf(x);
    c.* = cosf(x);
}

export fn sinf(x: f32) f32 {
    return sin32(x);
}

export fn cosf(x: f32) f32 {
    return cos32(x);
}

export fn tanf(x: f32) f32 {
    return tan32(x);
}

// ---------------------------------------------------------------- f64

fn high_word(x: f64) u32 {
    return (#bit_cast(u64, x) >> 32) as u32 & 0x7fffffff;
}

pub fn sin64(x: f64) f64 {
    const ix = high_word(x);
    if (ix <= 0x3fe921fb) { // |x| ~< π/4
        if (ix < 0x3e500000) return x; // |x| < 2^-26
        return k_sin(x, 0.0, 0);
    }
    if (ix >= 0x7ff00000) return x - x; // 无穷、NaN
    var y: [2]f64 = undefined;
    const n = rem_pio2(x, &y);
    return switch (n & 3) {
        0 => k_sin(y[0], y[1], 1),
        1 => k_cos(y[0], y[1]),
        2 => -k_sin(y[0], y[1], 1),
        else => -k_cos(y[0], y[1]),
    };
}

pub fn cos64(x: f64) f64 {
    const ix = high_word(x);
    if (ix <= 0x3fe921fb) {
        if (ix < 0x3e46a09e) return 1.0; // |x| < 2^-27·√2
        return k_cos(x, 0.0);
    }
    if (ix >= 0x7ff00000) return x - x;
    var y: [2]f64 = undefined;
    const n = rem_pio2(x, &y);
    return switch (n & 3) {
        0 => k_cos(y[0], y[1]),
        1 => -k_sin(y[0], y[1], 1),
        2 => -k_cos(y[0], y[1]),
        else => k_sin(y[0], y[1], 1),
    };
}

pub fn tan64(x: f64) f64 {
    const ix = high_word(x);
    if (ix <= 0x3fe921fb) {
        if (ix < 0x3e400000) return x; // |x| < 2^-27
        return k_tan(x, 0.0, false);
    }
    if (ix >= 0x7ff00000) return x - x;
    var y: [2]f64 = undefined;
    const n = rem_pio2(x, &y);
    return k_tan(y[0], y[1], n & 1 != 0);
}

// sin、cos、tan 在 [-π/4, π/4] 上的核：x + y 是约化后的参数（y 是尾数以下的部分）
fn k_cos(x: f64, y: f64) f64 {
    const c1 = 4.16666666666666019037e-02;
    const c2 = -1.38888888888741095749e-03;
    const c3 = 2.48015872894767294178e-05;
    const c4 = -2.75573143513906633035e-07;
    const c5 = 2.08757232129817482790e-09;
    const c6 = -1.13596475577881948265e-11;
    const z = x * x;
    const zs = z * z;
    const r = z * (c1 + z * (c2 + z * c3)) + zs * zs * (c4 + z * (c5 + z * c6));
    const hz = 0.5 * z;
    const w = 1.0 - hz;
    return w + (((1.0 - w) - hz) + (z * r - x * y));
}

fn k_sin(x: f64, y: f64, iy: i32) f64 {
    const s1 = -1.66666666666666324348e-01;
    const s2 = 8.33333333332248946124e-03;
    const s3 = -1.98412698298579493134e-04;
    const s4 = 2.75573137070700676789e-06;
    const s5 = -2.50507602534068634195e-08;
    const s6 = 1.58969099521155010221e-10;
    const z = x * x;
    const w = z * z;
    const r = s2 + z * (s3 + z * s4) + z * w * (s5 + z * s6);
    const v = z * x;
    if (iy == 0) return x + v * (s1 + z * r);
    return x - ((z * (0.5 * y - v * r) - y) - v * s1);
}

const tan_t = [13]f64{
    3.33333333333334091986e-01, 1.33333333333201242699e-01, 5.39682539762260521377e-02, 2.18694882948595424599e-02,
    8.86323982359930005737e-03, 3.59207910759131235356e-03, 1.45620945432529025516e-03, 5.88041240820264096874e-04,
    2.46463134818469906812e-04, 7.81794442939557092300e-05, 7.14072491382608190305e-05, -1.85586374855275456654e-05,
    2.59073051863633712884e-05,
};

// odd：约化时落在奇数个 π/2 上，要的是 -1/tan
fn k_tan(x_in: f64, y_in: f64, odd: bool) f64 {
    const pio4 = 7.85398163397448278999e-01;
    const pio4lo = 3.06161699786838301793e-17;
    var x = x_in;
    var y = y_in;
    const hx = (#bit_cast(u64, x) >> 32) as u32;
    const big = (hx & 0x7fffffff) >= 0x3fe59428; // |x| >= 0.6744
    const negative = hx >> 31 != 0;
    if (big) {
        if (negative) {
            x = -x;
            y = -y;
        }
        x = (pio4 - x) + (pio4lo - y);
        y = 0.0;
    }
    const t = &tan_t;
    const z = x * x;
    var w = z * z;
    var r = t[1] + w * (t[3] + w * (t[5] + w * (t[7] + w * (t[9] + w * t[11]))));
    var v = z * (t[2] + w * (t[4] + w * (t[6] + w * (t[8] + w * (t[10] + w * t[12])))));
    var s = z * x;
    r = y + z * (s * (r + v) + y) + s * t[0];
    w = x + r;
    if (big) {
        s = if (odd) -1.0 else 1.0;
        v = s - 2.0 * (x + (r - w * w / (w + s)));
        return if (negative) -v else v;
    }
    if (!odd) return w;
    // -1/(x+r) 算准：w、a 只留高 32 位再补上
    const w0 = #bit_cast(f64, #bit_cast(u64, w) & 0xffffffff00000000);
    v = r - (w0 - x);
    const a = -1.0 / w;
    const a0 = #bit_cast(f64, #bit_cast(u64, a) & 0xffffffff00000000);
    return a0 + a * (1.0 + a0 * w0 + a0 * v);
}

// ---------------------------------------------------------------- f32（在 f64 里算）

pub fn sin32(x: f32) f32 {
    const s1pio2 = 1.0 * pi / 2.0;
    const s2pio2 = 2.0 * pi / 2.0;
    const s3pio2 = 3.0 * pi / 2.0;
    const s4pio2 = 4.0 * pi / 2.0;
    const bits = #bit_cast(u32, x);
    const negative = bits >> 31 != 0;
    const ix = bits & 0x7fffffff;
    const xd = x as f64;
    if (ix <= 0x3f490fda) { // |x| ~<= π/4
        if (ix < 0x39800000) return x; // |x| < 2^-12
        return k_sinf(xd);
    }
    if (ix <= 0x407b53d1) { // |x| ~<= 5π/4
        if (ix <= 0x4016cbe3) return if (negative) -k_cosf(xd + s1pio2) else k_cosf(xd - s1pio2);
        return k_sinf(if (negative) -(xd + s2pio2) else -(xd - s2pio2));
    }
    if (ix <= 0x40e231d5) { // |x| ~<= 9π/4
        if (ix <= 0x40afeddf) return if (negative) k_cosf(xd + s3pio2) else -k_cosf(xd - s3pio2);
        return k_sinf(if (negative) xd + s4pio2 else xd - s4pio2);
    }
    if (ix >= 0x7f800000) return x - x;
    var y: f64 = 0.0;
    const n = rem_pio2f(x, &y);
    return switch (n & 3) {
        0 => k_sinf(y),
        1 => k_cosf(y),
        2 => k_sinf(-y),
        else => -k_cosf(y),
    };
}

pub fn cos32(x: f32) f32 {
    const c1pio2 = 1.0 * pi / 2.0;
    const c2pio2 = 2.0 * pi / 2.0;
    const c3pio2 = 3.0 * pi / 2.0;
    const c4pio2 = 4.0 * pi / 2.0;
    const bits = #bit_cast(u32, x);
    const negative = bits >> 31 != 0;
    const ix = bits & 0x7fffffff;
    const xd = x as f64;
    if (ix <= 0x3f490fda) {
        if (ix < 0x39800000) return 1.0;
        return k_cosf(xd);
    }
    if (ix <= 0x407b53d1) {
        if (ix > 0x4016cbe3) return -k_cosf(if (negative) xd + c2pio2 else xd - c2pio2);
        return if (negative) k_sinf(xd + c1pio2) else k_sinf(c1pio2 - xd);
    }
    if (ix <= 0x40e231d5) {
        if (ix > 0x40afeddf) return k_cosf(if (negative) xd + c4pio2 else xd - c4pio2);
        return if (negative) k_sinf(-xd - c3pio2) else k_sinf(xd - c3pio2);
    }
    if (ix >= 0x7f800000) return x - x;
    var y: f64 = 0.0;
    const n = rem_pio2f(x, &y);
    return switch (n & 3) {
        0 => k_cosf(y),
        1 => k_sinf(-y),
        2 => -k_cosf(y),
        else => k_sinf(y),
    };
}

pub fn tan32(x: f32) f32 {
    const t1pio2 = 1.0 * pi / 2.0;
    const t2pio2 = 2.0 * pi / 2.0;
    const t3pio2 = 3.0 * pi / 2.0;
    const t4pio2 = 4.0 * pi / 2.0;
    const bits = #bit_cast(u32, x);
    const negative = bits >> 31 != 0;
    const ix = bits & 0x7fffffff;
    const xd = x as f64;
    if (ix <= 0x3f490fda) {
        if (ix < 0x39800000) return x;
        return k_tanf(xd, false);
    }
    if (ix <= 0x407b53d1) {
        if (ix <= 0x4016cbe3) return k_tanf(if (negative) xd + t1pio2 else xd - t1pio2, true);
        return k_tanf(if (negative) xd + t2pio2 else xd - t2pio2, false);
    }
    if (ix <= 0x40e231d5) {
        if (ix <= 0x40afeddf) return k_tanf(if (negative) xd + t3pio2 else xd - t3pio2, true);
        return k_tanf(if (negative) xd + t4pio2 else xd - t4pio2, false);
    }
    if (ix >= 0x7f800000) return x - x;
    var y: f64 = 0.0;
    const n = rem_pio2f(x, &y);
    return k_tanf(y, n & 1 != 0);
}

const pi = 3.14159265358979311600e+00;

fn k_cosf(x: f64) f32 {
    const c0 = -0.499999997251031;
    const c1 = 0.04166662332373906;
    const c2 = -0.001388676377460993;
    const c3 = 2.439044879627741e-05;
    const z = x * x;
    const w = z * z;
    const r = c2 + z * c3;
    return (((1.0 + z * c0) + w * c1) + (w * z) * r) as f32;
}

fn k_sinf(x: f64) f32 {
    const s1 = -0.16666666641626524;
    const s2 = 0.008333329385889463;
    const s3 = -0.00019839334836096632;
    const s4 = 2.718311493989822e-06;
    const z = x * x;
    const w = z * z;
    const r = s3 + z * s4;
    const s = z * x;
    return ((x + s * (s1 + z * s2)) + s * w * r) as f32;
}

fn k_tanf(x: f64, odd: bool) f32 {
    const t0 = 0.3333313950307914;
    const t1 = 0.13339200271297674;
    const t2 = 0.05338123784456704;
    const t3 = 0.024528318116654728;
    const t4 = 0.002974357433599673;
    const t5 = 0.009465647849436732;
    const z = x * x;
    const r = t4 + z * t5;
    const t = t2 + z * t3;
    const w = z * z;
    const s = z * x;
    const u = t0 + z * t1;
    const r0 = (x + s * u) + (s * w) * (t + w * r);
    return (if (odd) -1.0 / r0 else r0) as f32;
}

// ---------------------------------------------------------------- 约化到 [-π/4, π/4]：x = n·π/2 + y

const toint = 1.5 / 2.220446049250313e-16; // 1.5 / f64 的 ε：加了再减掉就是四舍五入到整数
const invpio2 = 6.36619772367581382433e-01;

const pio2_1 = 1.57079632673412561417e+00; // π/2 的前 33 位
const pio2_1t = 6.07710050650619224932e-11; // π/2 - pio2_1
const pio2_2 = 6.07710050630396597660e-11; // 再 33 位
const pio2_2t = 2.02226624879595063154e-21;
const pio2_3 = 2.02226624871116645580e-21; // 再 33 位
const pio2_3t = 8.47842766036889956997e-32;

// 中等大小的（|x| 不过 2^20·π/2）：n = round(x·2/π)，x - n·π/2 分三轮减（每轮多 33 位）
fn rem_medium(ix: u32, x: f64, y: *[2]f64) i32 {
    const pio4 = 0.7853981633974483;
    var fnum = x * invpio2 + toint - toint;
    var n = fnum as i32;
    var r = x - fnum * pio2_1;
    var w = fnum * pio2_1t;
    if (r - w < -pio4) {
        n -= 1;
        fnum -= 1.0;
        r = x - fnum * pio2_1;
        w = fnum * pio2_1t;
    } else if (r - w > pio4) {
        n += 1;
        fnum += 1.0;
        r = x - fnum * pio2_1;
        w = fnum * pio2_1t;
    }
    y[0] = r - w;
    const ex = (ix >> 20) as i32;
    var ey = ((#bit_cast(u64, y[0]) >> 52) & 0x7ff) as i32;
    if (ex - ey > 16) {
        var t = r;
        w = fnum * pio2_2;
        r = t - w;
        w = fnum * pio2_2t - ((t - r) - w);
        y[0] = r - w;
        ey = ((#bit_cast(u64, y[0]) >> 52) & 0x7ff) as i32;
        if (ex - ey > 49) {
            t = r;
            w = fnum * pio2_3;
            r = t - w;
            w = fnum * pio2_3t - ((t - r) - w);
            y[0] = r - w;
        }
    }
    y[1] = (r - y[0]) - w;
    return n;
}

fn rem_pio2(x: f64, y: *[2]f64) i32 {
    const bits = #bit_cast(u64, x);
    const negative = bits >> 63 != 0;
    const ix = (bits >> 32) as u32 & 0x7fffffff;
    if (ix <= 0x400f6a7a) { // |x| ~<= 5π/4
        if ((ix & 0xfffff) == 0x921fb) return rem_medium(ix, x, y); // |x| 接近 π/2、π：要更准的约化
        const k: f64 = if (ix <= 0x4002d97c) 1.0 else 2.0; // |x| ~<= 3π/4
        return small(x, k, negative, y);
    }
    if (ix <= 0x401c463b) { // |x| ~<= 9π/4
        if (ix <= 0x4015fdbc) { // |x| ~<= 7π/4
            if (ix == 0x4012d97c) return rem_medium(ix, x, y); // |x| 接近 3π/2
            return small(x, 3.0, negative, y);
        }
        if (ix == 0x401921fb) return rem_medium(ix, x, y); // |x| 接近 2π
        return small(x, 4.0, negative, y);
    }
    if (ix < 0x413921fb) return rem_medium(ix, x, y); // |x| ~< 2^20·π/2
    if (ix >= 0x7ff00000) {
        y[0] = x - x;
        y[1] = y[0];
        return 0;
    }
    // 大的：|x| 拆成三段 24 位的整数（e0 是 2 的幂次），交给 Payne–Hanek
    var z = #bit_cast(f64, (bits & (~(0 as u64) >> 12)) | ((0x3ff + 23) as u64 << 52));
    var tx: [3]f64 = undefined;
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        tx[i] = (z as i32) as f64;
        z = (z - tx[i]) * 16777216.0;
    }
    tx[i] = z;
    while (tx[i] == 0.0) i -= 1;
    var ty: [3]f64 = undefined;
    const n = rem_pio2_large(&tx, &ty, (ix >> 20) as i32 - (0x3ff + 23), (i + 1) as i32, 1);
    if (negative) {
        y[0] = -ty[0];
        y[1] = -ty[1];
        return -n;
    }
    y[0] = ty[0];
    y[1] = ty[1];
    return n;
}

// |x| 在 k·π/2 附近（k = 1～4）：减一轮就够
fn small(x: f64, k: f64, negative: bool, y: *[2]f64) i32 {
    if (!negative) {
        const z = x - k * pio2_1;
        y[0] = z - k * pio2_1t;
        y[1] = (z - y[0]) - k * pio2_1t;
        return k as i32;
    }
    const z = x + k * pio2_1;
    y[0] = z + k * pio2_1t;
    y[1] = (z - y[0]) + k * pio2_1t;
    return -(k as i32);
}

// f32 的约化：中等的一轮就够（在 f64 里算），大的交给 Payne–Hanek
fn rem_pio2f(x: f32, y: *f64) i32 {
    const pio4 = 0.7853981852531433;
    const pio2_1f = 1.57079631090164184570e+00; // π/2 的前 25 位
    const pio2_1tf = 1.58932547735281966916e-08;
    const bits = #bit_cast(u32, x);
    const ix = bits & 0x7fffffff;
    const xd = x as f64;
    if (ix < 0x4dc90fdb) { // |x| ~< 2^28·π/2
        var fnum = xd * invpio2 + toint - toint;
        var n = fnum as i32;
        y.* = xd - fnum * pio2_1f - fnum * pio2_1tf;
        if (y.* < -pio4) {
            n -= 1;
            fnum -= 1.0;
            y.* = xd - fnum * pio2_1f - fnum * pio2_1tf;
        } else if (y.* > pio4) {
            n += 1;
            fnum += 1.0;
            y.* = xd - fnum * pio2_1f - fnum * pio2_1tf;
        }
        return n;
    }
    if (ix >= 0x7f800000) {
        y.* = xd - xd;
        return 0;
    }
    const e0 = (ix >> 23) - (0x7f + 23); // ilogb(|x|) - 23
    var tx = [1]f64{#bit_cast(f32, ix - (e0 << 23)) as f64};
    var ty: [3]f64 = undefined;
    const n = rem_pio2_large(&tx, &ty, e0 as i32, 1, 0);
    if (bits >> 31 != 0) {
        y.* = -ty[0];
        return -n;
    }
    y.* = ty[0];
    return n;
}

// 2/π 的二进制展开，每格 24 位（fdlibm 的 k_rem_pio2.c：f64 用到前 66 格）
const ipio2 = [66]i32{
    0xA2F983, 0x6E4E44, 0x1529FC, 0x2757D1, 0xF534DD, 0xC0DB62,
    0x95993C, 0x439041, 0xFE5163, 0xABDEBB, 0xC561B7, 0x246E3A,
    0x424DD2, 0xE00649, 0x2EEA09, 0xD1921C, 0xFE1DEB, 0x1CB129,
    0xA73EE8, 0x8235F5, 0x2EBB44, 0x84E99C, 0x7026B4, 0x5F7E41,
    0x3991D6, 0x398353, 0x39F49C, 0x845F8B, 0xBDF928, 0x3B1FF8,
    0x97FFDE, 0x05980F, 0xEF2F11, 0x8B5A0A, 0x6D1F6D, 0x367ECF,
    0x27CB09, 0xB74F46, 0x3F669E, 0x5FEA2D, 0x7527BA, 0xC7EBE5,
    0xF17B3D, 0x0739F7, 0x8A5292, 0xEA6BFB, 0x5FB11F, 0x8D5D08,
    0x560330, 0x46FC7B, 0x6BABF0, 0xCFBC20, 0x9AF436, 0x1DA9E3,
    0x91615E, 0xE61B08, 0x659985, 0x5F14A0, 0x68408D, 0xFFD880,
    0x4D7327, 0x310606, 0x1556CA, 0x73A8C9, 0x60E27B, 0xC08C6B,
};

// π/2 拆成 8 段，每段 24 位
const pio2_parts = [8]f64{
    1.57079625129699707031e+00, 7.54978941586159635335e-08, 5.39030252995776476554e-15, 3.28200341580791294123e-22,
    1.27065575308067607349e-29, 1.22933308981111328932e-36, 2.73370053816464559624e-44, 2.16741683877804819444e-51,
};

// Payne–Hanek：x = Σ tx[i]·2^(e0-24i)（24 位一段的整数），算 x·2/π 的小数部分里够用的那几段，
// 返回 n 的低 3 位、y 是余下的（prec 0：一个 f64，1：两个）
fn rem_pio2_large(x: []const f64, y: []f64, e0: i32, nx: i32, prec: usize) i32 {
    const jk: i32 = if (prec == 0) 3 else 4; // 起头算几段
    const jp = jk;
    const jx = nx - 1;
    const jv: i32 = if (e0 < 3) 0 else (e0 - 3) / 24; // e0 - 3 为负时 floor 也是负的，都按 0
    var q0 = e0 - 24 * (jv + 1);
    var iq: [20]i32 = undefined;
    var f: [20]f64 = undefined;
    var fq: [20]f64 = undefined;
    var q: [20]f64 = undefined;
    // f[0..jx+jk] = ipio2[jv-jx .. jv+jk]
    var j = jv - jx;
    var i: i32 = 0;
    while (i <= jx + jk) {
        f[i as usize] = if (j < 0) 0.0 else ipio2[j as usize] as f64;
        i += 1;
        j += 1;
    }
    i = 0;
    while (i <= jk) : (i += 1) {
        var fw: f64 = 0.0;
        j = 0;
        while (j <= jx) : (j += 1) fw += x[j as usize] * f[(jx + i - j) as usize];
        q[i as usize] = fw;
    }
    var jz = jk;
    var n: i32 = 0;
    var ih: i32 = 0;
    var z: f64 = 0.0;
    while (true) { // 精度不够时多算几段再来（fdlibm 的 goto recompute）
        // q[0..jz] 的和拆成 24 位一段的整数 iq
        i = 0;
        j = jz;
        z = q[jz as usize];
        while (j > 0) {
            const fw = ((z / 16777216.0) as i32) as f64;
            iq[i as usize] = (z - 16777216.0 * fw) as i32;
            z = q[(j - 1) as usize] + fw;
            i += 1;
            j -= 1;
        }
        z = scalbn(z, q0);
        z -= 8.0 * #floor(z * 0.125); // 去掉 8 以上的整数部分
        n = z as i32;
        z -= n as f64;
        ih = 0;
        if (q0 > 0) { // 要 iq[jz-1] 定 n
            const k = jz - 1;
            const top = iq[k as usize] >> ((24 - q0) as u5);
            n += top;
            iq[k as usize] -= top << ((24 - q0) as u5);
            ih = iq[k as usize] >> ((23 - q0) as u5);
        } else if (q0 == 0) {
            ih = iq[(jz - 1) as usize] >> 23;
        } else if (z >= 0.5) {
            ih = 2;
        }
        if (ih > 0) { // 小数部分过了 0.5：取 1 - q
            n += 1;
            var carry: i32 = 0;
            i = 0;
            while (i < jz) : (i += 1) {
                const v = iq[i as usize];
                if (carry == 0) {
                    if (v != 0) {
                        carry = 1;
                        iq[i as usize] = 0x1000000 - v;
                    }
                } else {
                    iq[i as usize] = 0xffffff - v;
                }
            }
            if (q0 == 1) {
                iq[(jz - 1) as usize] &= 0x7fffff;
            } else if (q0 == 2) {
                iq[(jz - 1) as usize] &= 0x3fffff;
            }
            if (ih == 2) {
                z = 1.0 - z;
                if (carry != 0) z -= scalbn(1.0, q0);
            }
        }
        if (z == 0.0) {
            var any: i32 = 0;
            i = jz - 1;
            while (i >= jk) : (i -= 1) any |= iq[i as usize];
            if (any == 0) { // 抵消得太多：再算几段
                var k: i32 = 1;
                while (iq[(jk - k) as usize] == 0) k += 1;
                i = jz + 1;
                while (i <= jz + k) : (i += 1) {
                    f[(jx + i) as usize] = ipio2[(jv + i) as usize] as f64;
                    var fw: f64 = 0.0;
                    j = 0;
                    while (j <= jx) : (j += 1) fw += x[j as usize] * f[(jx + i - j) as usize];
                    q[i as usize] = fw;
                }
                jz += k;
                continue;
            }
        }
        break;
    }
    // 去掉末尾为 0 的段，或者把 z 拆回 24 位一段
    if (z == 0.0) {
        jz -= 1;
        q0 -= 24;
        while (iq[jz as usize] == 0) {
            jz -= 1;
            q0 -= 24;
        }
    } else {
        z = scalbn(z, -q0);
        if (z >= 16777216.0) {
            const fw = ((z / 16777216.0) as i32) as f64;
            iq[jz as usize] = (z - 16777216.0 * fw) as i32;
            jz += 1;
            q0 += 24;
            iq[jz as usize] = fw as i32;
        } else {
            iq[jz as usize] = z as i32;
        }
    }
    // 换回浮点、乘 π/2
    var fw = scalbn(1.0, q0);
    i = jz;
    while (i >= 0) : (i -= 1) {
        q[i as usize] = fw * (iq[i as usize] as f64);
        fw /= 16777216.0;
    }
    i = jz;
    while (i >= 0) : (i -= 1) {
        fw = 0.0;
        var k: i32 = 0;
        while (k <= jp and k <= jz - i) : (k += 1) fw += pio2_parts[k as usize] * q[(i + k) as usize];
        fq[(jz - i) as usize] = fw;
    }
    // 加起来：小的先加
    fw = 0.0;
    i = jz;
    while (i >= 0) : (i -= 1) fw += fq[i as usize];
    y[0] = if (ih == 0) fw else -fw;
    if (prec != 0) {
        fw = fq[0] - fw;
        i = 1;
        while (i <= jz) : (i += 1) fw += fq[i as usize];
        y[1] = if (ih == 0) fw else -fw;
    }
    return n & 7;
}

// x·2^n，不经 C 库（指数超出范围时分两步乘，次正规数照样对）
pub fn scalbn(x: f64, n_in: i32) f64 {
    var y = x;
    var n = n_in;
    if (n > 1023) {
        y *= 8.98846567431158e307; // 2^1023
        n -= 1023;
        if (n > 1023) {
            y *= 8.98846567431158e307;
            n -= 1023;
            if (n > 1023) n = 1023;
        }
    } else if (n < -1022) {
        // 2^-1022·2^53：分两步，避免两次舍入
        y *= 2.004168360008973e-292;
        n += 1022 - 53;
        if (n < -1022) {
            y *= 2.004168360008973e-292;
            n += 1022 - 53;
            if (n < -1022) n = -1022;
        }
    }
    return y * #bit_cast(f64, ((0x3ff + n) as u64) << 52);
}

// ---------------------------------------------------------------- 测试

import .vectors; // 单独读进来（运行时的模块）时看不见同一个文件夹的名字：显式导入

// 测试用（这个文件夹的几个文件共用）：差不过 ulps 个 ulp（同号，或者都是 NaN）
pub fn near(got: f64, want: f64, ulps: u64) bool {
    if (got == want) return true;
    if (got != got and want != want) return true; // 都是 NaN
    const a = #bit_cast(i64, got);
    const b = #bit_cast(i64, want);
    if ((a < 0) != (b < 0)) return false;
    const d = if (a > b) a - b else b - a;
    return d as u64 <= ulps;
}

test "三角函数：特殊值和常见的角" {
    try #expect(sin64(0.0) == 0.0 and cos64(0.0) == 1.0 and tan64(0.0) == 0.0);
    try #expect(near(sin64(pi / 6.0), 0.49999999999999994, 1));
    try #expect(near(cos64(pi / 3.0), 0.5000000000000001, 1));
    try #expect(near(tan64(pi / 4.0), 0.9999999999999999, 1));
    try #expect(near(sin64(1.0), 0.8414709848078965, 1));
    try #expect(near(cos64(1.0), 0.5403023058681398, 1));
    try #expect(near(tan64(1.0), 1.5574077246549023, 1));
    try #expect(near(sin64(100.0), -0.5063656411097588, 1));
    try #expect(near(sin64(1e22), -0.8522008497671888, 1)); // 大的参数（Payne–Hanek）
    try #expect(near(cos64(1e22), 0.5232147853951389, 1));
    try #expect(near(sin64(-3.0), -0.1411200080598672, 1));
    const inf = #bit_cast(f64, 0x7ff0000000000000 as u64);
    try #expect(sin64(inf) != sin64(inf) and cos64(-inf) != cos64(-inf));
    try #expect(near(sin32(1.0) as f64, (0.84147096 as f32) as f64, 1));
    try #expect(near(cos32(1e10) as f64, (0.87311965 as f32) as f64, 1));
    try #expect(near(tan32(-2.5) as f64, (0.74702233 as f32) as f64, 1));
}

// 输入、正确舍入的结果按位给（vectors.bsl，tools/gen_libm_vectors.py 用 mpmath 算的）：差不过 1 ulp。失败时 #expect 打出 x、got、want
pub fn check64(f: *fn (f64) f64, cases: []const [2]u64) !void {
    for c in cases {
        const x = #bit_cast(f64, c[0]);
        const want = #bit_cast(f64, c[1]);
        const got = f(x);
        try #expect(near(got, want, 1));
    }
}

pub fn check32(f: *fn (f32) f32, cases: []const [2]u32) !void {
    for c in cases {
        const x = #bit_cast(f32, c[0]);
        const want = #bit_cast(f32, c[1]);
        const got = f(x);
        try #expect(near32(got, want));
    }
}

pub fn near32(got: f32, want: f32) bool {
    if (got == want or (got != got and want != want)) return true;
    const a = #bit_cast(i32, got);
    const b = #bit_cast(i32, want);
    return (a < 0) == (b < 0) and (if (a > b) a - b else b - a) <= 1;
}

test "三角函数：和 mpmath 算的正确舍入的结果差不过 1 ulp（大小、π/2 的倍数附近、很大的参数）" {
    try check64(sin64, &vectors.sin_f64);
    try check64(cos64, &vectors.cos_f64);
    try check64(tan64, &vectors.tan_f64);
    try check32(sin32, &vectors.sin_f32);
    try check32(cos32, &vectors.cos_f32);
    try check32(tan32, &vectors.tan_f32);
}
