//! 幂（pow、powf）和整数次幂（compiler-rt 的 __powidf2、__powisf2，#powi 用）：pow 照 fdlibm 的 e_pow.c（Sun 的许可，
//! FreeBSD msun 的那份）——log2(|x|) 算到双倍精度（t1 + t2），乘 y 拆成高低两半，再 2^(…) 拼回去；误差在 1 ulp 以内。
//! powf 在 f64 里算 pow 再舍入到 f32（f64 的误差远小于 f32 的 1 ulp，特殊值的规矩一样）。说明见 trig.bsl 开头。

import .trig.{scalbn}; // 单独读进来（运行时的模块）时看不见同一个文件夹的名字

export fn pow(x: f64, y: f64) f64 {
    return pow64(x, y);
}

export fn powf(x: f32, y: f32) f32 {
    return pow64(x as f64, y as f64) as f32;
}

// a^b，b 是整数（compiler-rt 的语义：按二进制位乘，负的取倒数）
export fn __powidf2(a: f64, b: i32) f64 {
    return powi(a, b);
}

export fn __powisf2(a: f32, b: i32) f32 {
    return powi(a as f64, b) as f32;
}

fn powi(a_in: f64, b_in: i32) f64 {
    const negative = b_in < 0;
    var a = a_in;
    var b = b_in;
    var r: f64 = 1.0;
    while (true) {
        if (b & 1 != 0) r *= a;
        b = b / 2; // 向零取整
        if (b == 0) break;
        a *= a;
    }
    return if (negative) 1.0 / r else r;
}

fn low_word(x: f64) u32 {
    return #trunc(u32, #bit_cast(u64, x));
}

fn high_word(x: f64) i32 {
    return #bit_cast(i32, (#bit_cast(u64, x) >> 32) as u32);
}

fn with_low(x: f64, lo: u32) f64 {
    return #bit_cast(f64, (#bit_cast(u64, x) & 0xffffffff00000000) | (lo as u64));
}

fn with_high(x: f64, hi: i32) f64 {
    return #bit_cast(f64, ((#bit_cast(u32, hi) as u64) << 32) | (#bit_cast(u64, x) & 0xffffffff));
}

const inf = #bit_cast(f64, 0x7ff0000000000000 as u64); // fdlibm 写 huge·huge（上溢）、tiny·tiny（下溢）：直接给结果

pub fn pow64(x: f64, y: f64) f64 {
    const bp = [2]f64{ 1.0, 1.5 };
    const dp_h = [2]f64{ 0.0, 5.84962487220764160156e-01 };
    const dp_l = [2]f64{ 0.0, 1.35003920212974897128e-08 };
    const two53 = 9007199254740992.0;
    const l1 = 5.99999999999994648725e-01;
    const l2 = 4.28571428578550184252e-01;
    const l3 = 3.33333329818377432918e-01;
    const l4 = 2.72728123808534006489e-01;
    const l5 = 2.30660745775561754067e-01;
    const l6 = 2.06975017800338417784e-01;
    const p1 = 1.66666666666666019037e-01;
    const p2 = -2.77777777770155933842e-03;
    const p3 = 6.61375632143793436117e-05;
    const p4 = -1.65339022054652515390e-06;
    const p5 = 4.13813679705723846039e-08;
    const lg2 = 6.93147180559945286227e-01;
    const lg2_h = 6.93147182464599609375e-01;
    const lg2_l = -1.90465429995776804525e-09;
    const ovt = 8.0085662595372944372e-17; // -(1024 - log2(上溢 + 0.5 ulp))
    const cp = 9.61796693925975554329e-01; // 2/(3·ln2)
    const cp_h = 9.61796700954437255859e-01;
    const cp_l = -7.02846165095275826516e-09;
    const ivln2 = 1.44269504088896338700e+00;
    const ivln2_h = 1.44269502162933349609e+00;
    const ivln2_l = 1.92596299112661746887e-08;

    const hx = high_word(x);
    const lx = low_word(x);
    const hy = high_word(y);
    const ly = low_word(y);
    var ix = hx & 0x7fffffff;
    const iy = hy & 0x7fffffff;
    if ((iy | #bit_cast(i32, ly)) == 0) return 1.0; // x^0
    if (hx == 0x3ff00000 and lx == 0) return 1.0; // 1^y，y 是 NaN 也是
    if (ix > 0x7ff00000 or (ix == 0x7ff00000 and lx != 0) or iy > 0x7ff00000 or (iy == 0x7ff00000 and ly != 0))
        return x + y; // NaN

    // x < 0 时 y 是不是整数：0 不是，1 奇数，2 偶数
    var yisint: i32 = 0;
    if (hx < 0) {
        if (iy >= 0x43400000) {
            yisint = 2; // |y| >= 2^53：偶数
        } else if (iy >= 0x3ff00000) {
            const k = (iy >> 20) - 0x3ff;
            if (k > 20) {
                const j = ly >> ((52 - k) as u5);
                if (j << ((52 - k) as u5) == ly) yisint = 2 - #bit_cast(i32, j & 1);
            } else if (ly == 0) {
                const j = iy >> ((20 - k) as u5);
                if (j << ((20 - k) as u5) == iy) yisint = 2 - (j & 1);
            }
        }
    }
    // y 的特殊值
    if (ly == 0) {
        if (iy == 0x7ff00000) { // ±inf
            if (((ix - 0x3ff00000) | #bit_cast(i32, lx)) == 0) return 1.0; // (-1)^±inf
            if (ix >= 0x3ff00000) return if (hy >= 0) y else 0.0; // |x| > 1
            return if (hy < 0) -y else 0.0; // |x| < 1
        }
        if (iy == 0x3ff00000) return if (hy < 0) 1.0 / x else x; // y = ±1
        if (hy == 0x40000000) return x * x; // y = 2
        if (hy == 0x3fe00000 and hx >= 0) return #sqrt(x); // y = 0.5，x >= +0
    }
    var ax = #abs(x);
    // x 的特殊值：±0、±inf、±1
    if (lx == 0 and (ix == 0x7ff00000 or ix == 0 or ix == 0x3ff00000)) {
        var z = ax;
        if (hy < 0) z = 1.0 / z;
        if (hx < 0) {
            if (((ix - 0x3ff00000) | yisint) == 0) {
                z = (z - z) / (z - z); // (-1)^不是整数：NaN
            } else if (yisint == 1) {
                z = -z;
            }
        }
        return z;
    }
    var n: i32 = if (hx < 0) 0 else -1; // ((u32)hx >> 31) - 1
    if ((n | yisint) == 0) return (x - x) / (x - x); // 负数的非整数次幂：NaN
    var s: f64 = 1.0; // 结果的符号：负数的奇数次幂是负的
    if ((n | (yisint - 1)) == 0) s = -1.0;

    var t1: f64 = 0.0;
    var t2: f64 = 0.0;
    if (iy > 0x41e00000) { // |y| > 2^31
        if (iy > 0x43f00000) { // |y| > 2^64：一定上溢或下溢
            if (ix <= 0x3fefffff) return if (hy < 0) inf else 0.0;
            if (ix >= 0x3ff00000) return if (hy > 0) inf else 0.0;
        }
        if (ix < 0x3fefffff) return if (hy < 0) s * inf else s * 0.0;
        if (ix > 0x3ff00000) return if (hy > 0) s * inf else s * 0.0;
        // |1 - x| <= 2^-20：log(x) 用 x - x²/2 + x³/3 - x⁴/4
        const t = ax - 1.0;
        const w = (t * t) * (0.5 - t * (3.3333333333333331e-01 - t * 0.25));
        const u = ivln2_h * t;
        const v = t * ivln2_l - w * ivln2;
        t1 = with_low(u + v, 0);
        t2 = v - (t1 - u);
    } else {
        n = 0;
        if (ix < 0x00100000) { // 次正规数
            ax *= two53;
            n -= 53;
            ix = high_word(ax);
        }
        n += (ix >> 20) - 0x3ff;
        const j = ix & 0x000fffff;
        ix = j | 0x3ff00000; // 化到 [1, 2)
        var k: usize = 0;
        if (j <= 0x3988e) { // |x| < √(3/2)
            k = 0;
        } else if (j < 0xbb67a) { // |x| < √3
            k = 1;
        } else {
            k = 0;
            n += 1;
            ix -= 0x00100000;
        }
        ax = with_high(ax, ix);
        // ss = s_h + s_l = (x - 1)/(x + 1) 或者 (x - 1.5)/(x + 1.5)
        const u = ax - bp[k];
        const v = 1.0 / (ax + bp[k]);
        const ss = u * v;
        const s_h = with_low(ss, 0);
        var t_h = with_high(0.0, ((ix >> 1) | 0x20000000) + 0x00080000 + ((k as i32) << 18));
        var t_l = ax - (t_h - bp[k]);
        const s_l = v * ((u - s_h * t_h) - s_h * t_l);
        // log(ax)
        var s2 = ss * ss;
        var r = s2 * s2 * (l1 + s2 * (l2 + s2 * (l3 + s2 * (l4 + s2 * (l5 + s2 * l6)))));
        r += s_l * (s_h + ss);
        s2 = s_h * s_h;
        t_h = with_low(3.0 + s2 + r, 0);
        t_l = r - ((t_h - 3.0) - s2);
        const u2 = s_h * t_h;
        const v2 = s_l * t_h + t_l * ss;
        const p_h = with_low(u2 + v2, 0);
        const p_l = v2 - (p_h - u2);
        const z_h = cp_h * p_h;
        const z_l = cp_l * p_h + p_l * cp + dp_l[k];
        // log2(ax) = n + dp_h + z_h + z_l
        const t = n as f64;
        t1 = with_low(((z_h + z_l) + dp_h[k]) + t, 0);
        t2 = z_l - (((t1 - t) - dp_h[k]) - z_h);
    }

    // (y1 + y2)·(t1 + t2)
    const y1 = with_low(y, 0);
    var p_l = (y - y1) * t1 + y * t2;
    var p_h = y1 * t1;
    var z = p_l + p_h;
    var j = high_word(z);
    const i = #bit_cast(i32, low_word(z));
    if (j >= 0x40900000) { // z >= 1024
        if (((j - 0x40900000) | i) != 0) return s * inf;
        if (p_l + ovt > z - p_h) return s * inf;
    } else if ((j & 0x7fffffff) >= 0x4090cc00) { // z <= -1075
        if (((j -% #bit_cast(i32, 0xc090cc00 as u32)) | i) != 0) return s * 0.0;
        if (p_l <= z - p_h) return s * 0.0;
    }
    // 2^(p_h + p_l)
    const iz = j & 0x7fffffff;
    var k = (iz >> 20) - 0x3ff;
    n = 0;
    if (iz > 0x3fe00000) { // |z| > 0.5：n = [z + 0.5]
        n = j + (0x00100000 >> ((k + 1) as u5));
        k = ((n & 0x7fffffff) >> 20) - 0x3ff;
        const t = with_high(0.0, n & ~(0x000fffff >> (k as u5)));
        n = ((n & 0x000fffff) | 0x00100000) >> ((20 - k) as u5);
        if (j < 0) n = -n;
        p_h -= t;
    }
    const t = with_low(p_l + p_h, 0);
    const u = t * lg2_h;
    const v = (p_l - (t - p_h)) * lg2 + t * lg2_l;
    z = u + v;
    const w = v - (z - u);
    const tt = z * z;
    const tz = z - tt * (p1 + tt * (p2 + tt * (p3 + tt * (p4 + tt * p5))));
    const r = (z * tz) / (tz - 2.0) - (w + z * w);
    z = 1.0 - (r - z);
    j = high_word(z);
    j +%= #bit_cast(i32, #bit_cast(u32, n) << 20);
    if ((j >> 20) <= 0) {
        z = scalbn(z, n); // 次正规的结果
    } else {
        z = with_high(z, j);
    }
    return s * z;
}

// ---------------------------------------------------------------- 测试

import .vectors; // 单独读进来（运行时的模块）时看不见同一个文件夹的名字：显式导入
import .trig.{near, near32};

test "幂：和 mpmath 算的正确舍入的结果差不过 1 ulp" {
    for c in vectors.pow_f64 {
        const x = #bit_cast(f64, c[0]);
        const y = #bit_cast(f64, c[1]);
        const want = #bit_cast(f64, c[2]);
        const got = pow64(x, y);
        try #expect(near(got, want, 1));
    }
    for c in vectors.pow_f32 {
        const x = #bit_cast(f32, c[0]);
        const y = #bit_cast(f32, c[1]);
        const want = #bit_cast(f32, c[2]);
        const got = powf(x, y);
        try #expect(near32(got, want));
    }
}

test "幂：特殊值、整数次幂" {
    try #expect(pow64(2.0, 10.0) == 1024.0
        and pow64(-2.0, 3.0) == -8.0
        and pow64(-8.0, 1.0 / 3.0) != pow64(-8.0, 1.0 / 3.0));
    try #expect(pow64(0.0, -1.0) == inf and pow64(-0.0, -3.0) == -inf and pow64(-1.0, inf) == 1.0);
    try #expect(pow64(2.0, -1075.0) == 0.0 and pow64(2.0, 1024.0) == inf and pow64(9.0, 0.5) == 3.0);
    try #expect(__powidf2(3.0, 4) == 81.0 and __powidf2(2.0, -2) == 0.25 and __powisf2(1.5, 2) == 2.25);
}
