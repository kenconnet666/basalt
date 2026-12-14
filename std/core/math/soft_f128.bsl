//*
四精度（f128，IEEE binary128）的软件实现：加减乘除、比较、和别的浮点 / 整数互转、整数次幂。
LLVM 在没有四精度指令的目标上把 f128 的运算换成调 `__addtf3` 这些（compiler-rt / libgcc 的名字）；x86_64、aarch64 的 Linux、
安卓的 C 运行时自带，aarch64 的 macOS、Windows 的没有（long double 只是 double）。这些目标上装模块时把 soft_f128_abi 读进来，
用这里的实现导出那些名字（selfhost/load.bsl，同十进制读进 std.core.math.decimal 的做法）。

照 compiler-rt 的 fp_add_impl / fp_mul_impl / fp_extend_impl / fp_trunc_impl / fp_fixint_impl / int_to_fp_impl 和 comparetf2 写；
除法用逐位的长除法（多算三位再并上余数的粘滞位，舍入和加法共用一套），比 compiler-rt 的牛顿迭代慢，好验证。
都按位做、只用整数运算：这个文件里不能有 f128 的四则运算（在缺这些函数的目标上会调回自己）。舍入都是向最近的偶数。
*//

const sig_bits: u32 = 112;
const exp_bits: u32 = 15;
const max_exp: i32 = 0x7fff;
const bias: i32 = 16383;
const implicit_bit: u128 = (1 as u128) << 112;
const sig_mask: u128 = implicit_bit - 1;
const sign_bit: u128 = (1 as u128) << 127;
const abs_mask: u128 = sign_bit - 1;
const inf_rep: u128 = abs_mask ^ sig_mask;
const quiet_bit: u128 = implicit_bit >> 1;
const qnan_rep: u128 = inf_rep | quiet_bit;

pub fn rep(x: f128) u128 {
    return #bit_cast(u128, x);
}

pub fn from_rep(r: u128) f128 {
    return #bit_cast(f128, r);
}

// 移位：位数到 128 及以上的是 0（u128 的 << / >> 只收 0..127）
fn shl(x: u128, n: u32) u128 {
    return if (n >= 128) 0 else x << (n as u7);
}

fn shr(x: u128, n: u32) u128 {
    return if (n >= 128) 0 else x >> (n as u7);
}

// 右移，移掉的位不全是 0 时把最低位置 1（粘滞位）
fn shr_sticky(x: u128, n: u32) u128 {
    if (n == 0) return x;
    if (n >= 128) return if (x != 0) 1 else 0;
    const lost = (x << ((128 - n) as u7)) != 0;
    return (x >> (n as u7)) | (if (lost) 1 else 0);
}

fn exponent_of(r: u128) i32 {
    return #trunc(u16, (r >> 112) & 0x7fff) as i32;
}

// 非规格化数的尾数挪到隐含位上，返回对应的指数（1 - 挪的位数）
fn normalize(sig: *u128) i32 {
    const shift = #clz(sig.*) - #clz(implicit_bit);
    sig.* = shl(sig.*, shift);
    return 1 - (shift as i32);
}

// 尾数（带三位舍入位）、指数、符号 → 结果：非规格化的先右移，再向最近的偶数舍入（进位会进到指数里，溢出成无穷也对）
fn round_pack(sig0: u128, exp0: i32, sign: u128) u128 {
    var sig = sig0;
    var exp = exp0;
    if (exp >= max_exp) return inf_rep | sign;
    if (exp <= 0) {
        sig = shr_sticky(sig, (1 - exp) as u32);
        exp = 0;
    }
    const rgs = sig & 7;
    var r = ((sig >> 3) & sig_mask) | ((exp as u128) << 112) | sign;
    if (rgs > 4) r += 1;
    if (rgs == 4) r += r & 1;
    return r;
}

// ---------------------------------------------------------------- 加减

pub fn add(a: f128, b: f128) f128 {
    return from_rep(add_rep(rep(a), rep(b)));
}

pub fn sub(a: f128, b: f128) f128 {
    return from_rep(add_rep(rep(a), rep(b) ^ sign_bit));
}

fn add_rep(a0: u128, b0: u128) u128 {
    var a = a0;
    var b = b0;
    const a_abs = a & abs_mask;
    const b_abs = b & abs_mask;
    if (a_abs -% 1 >= inf_rep -% 1 or b_abs -% 1 >= inf_rep -% 1) { // 有 NaN、无穷或者 0
        if (a_abs > inf_rep) return a | quiet_bit;
        if (b_abs > inf_rep) return b | quiet_bit;
        if (a_abs == inf_rep) return if ((a ^ b) == sign_bit) qnan_rep else a; // +∞ + -∞
        if (b_abs == inf_rep) return b;
        if (a_abs == 0) return if (b_abs == 0) a & b else b; // (+0) + (-0) 是 +0
        if (b_abs == 0) return a;
    }
    if (b_abs > a_abs) {
        const t = a;
        a = b;
        b = t;
    }
    var a_exp = exponent_of(a);
    var b_exp = exponent_of(b);
    var a_sig = a & sig_mask;
    var b_sig = b & sig_mask;
    if (a_exp == 0) a_exp = normalize(&a_sig);
    if (b_exp == 0) b_exp = normalize(&b_sig);
    const sign = a & sign_bit;
    const subtraction = ((a ^ b) & sign_bit) != 0;
    a_sig = (a_sig | implicit_bit) << 3; // 多三位：保护位、舍入位、粘滞位
    b_sig = (b_sig | implicit_bit) << 3;
    b_sig = shr_sticky(b_sig, (a_exp - b_exp) as u32);
    if (subtraction) {
        a_sig -= b_sig;
        if (a_sig == 0) return 0; // 正好抵消：+0
        if (a_sig < implicit_bit << 3) {
            const shift = #clz(a_sig) - #clz(implicit_bit << 3);
            a_sig <<= shift as u7;
            a_exp -= shift as i32;
        }
    } else {
        a_sig += b_sig;
        if (a_sig & (implicit_bit << 4) != 0) {
            a_sig = shr_sticky(a_sig, 1);
            a_exp += 1;
        }
    }
    return round_pack(a_sig, a_exp, sign);
}

// ---------------------------------------------------------------- 乘

// 128 × 128 → 256 位：[高, 低]
fn wide_mul(a: u128, b: u128) [2]u128 {
    const m: u128 = 0xffff_ffff_ffff_ffff;
    const a0 = a & m;
    const a1 = a >> 64;
    const b0 = b & m;
    const b1 = b >> 64;
    const p00 = a0 * b0;
    const p01 = a0 * b1;
    const p10 = a1 * b0;
    const p11 = a1 * b1;
    const mid = (p00 >> 64) + (p01 & m) + (p10 & m);
    return .{ p11 + (p01 >> 64) + (p10 >> 64) + (mid >> 64), (p00 & m) | (mid << 64) };
}

pub fn mul(a: f128, b: f128) f128 {
    return from_rep(mul_rep(rep(a), rep(b)));
}

fn mul_rep(a: u128, b: u128) u128 {
    const sign = (a ^ b) & sign_bit;
    const a_abs = a & abs_mask;
    const b_abs = b & abs_mask;
    var a_exp = exponent_of(a);
    var b_exp = exponent_of(b);
    var a_sig = a & sig_mask;
    var b_sig = b & sig_mask;
    if (a_exp == 0 or a_exp == max_exp or b_exp == 0 or b_exp == max_exp) {
        if (a_abs > inf_rep) return a | quiet_bit;
        if (b_abs > inf_rep) return b | quiet_bit;
        if (a_abs == inf_rep) return if (b_abs != 0) a_abs | sign else qnan_rep; // ∞ × 0
        if (b_abs == inf_rep) return if (a_abs != 0) b_abs | sign else qnan_rep;
        if (a_abs == 0 or b_abs == 0) return sign;
        if (a_exp == 0) a_exp = normalize(&a_sig);
        if (b_exp == 0) b_exp = normalize(&b_sig);
    }
    // 一个尾数先左移 15 位：乘积在 [2^239, 2^241) 里，最高位是 256 位里的第 240 或 239 位（高半的第 112 或 111 位）
    const p = wide_mul(a_sig | implicit_bit, (b_sig | implicit_bit) << 15);
    var hi = p[0];
    var lo = p[1];
    var exp = a_exp + b_exp - bias;
    if (hi & implicit_bit != 0) { // 乘积在 [2, 4)
        exp += 1;
    } else {
        hi = (hi << 1) | (lo >> 127);
        lo <<= 1;
    }
    // 换成和加法一样的形式：隐含位在第 115 位、下面 3 位是舍入位，低半剩下的并成粘滞位
    const sig = (hi << 3) | (lo >> 125) | (if ((lo << 3) != 0) 1 else 0);
    return round_pack(sig, exp, sign);
}

// ---------------------------------------------------------------- 除

pub fn div(a: f128, b: f128) f128 {
    return from_rep(div_rep(rep(a), rep(b)));
}

fn div_rep(a: u128, b: u128) u128 {
    const sign = (a ^ b) & sign_bit;
    const a_abs = a & abs_mask;
    const b_abs = b & abs_mask;
    var a_exp = exponent_of(a);
    var b_exp = exponent_of(b);
    var a_sig = a & sig_mask;
    var b_sig = b & sig_mask;
    if (a_exp == 0 or a_exp == max_exp or b_exp == 0 or b_exp == max_exp) {
        if (a_abs > inf_rep) return a | quiet_bit;
        if (b_abs > inf_rep) return b | quiet_bit;
        if (a_abs == inf_rep) return if (b_abs == inf_rep) qnan_rep else a_abs | sign; // ∞ / ∞
        if (b_abs == inf_rep) return sign;
        if (a_abs == 0) return if (b_abs == 0) qnan_rep else sign; // 0 / 0
        if (b_abs == 0) return inf_rep | sign;
        if (a_exp == 0) a_exp = normalize(&a_sig);
        if (b_exp == 0) b_exp = normalize(&b_sig);
    }
    a_sig |= implicit_bit;
    b_sig |= implicit_bit;
    var exp = a_exp - b_exp + bias;
    if (a_sig < b_sig) { // 商在 [1, 2) 里：被除数先翻倍
        a_sig <<= 1;
        exp -= 1;
    }
    // 逐位的长除法：113 位的尾数再多 3 位，余数不是 0 时并成粘滞位
    var rem = a_sig;
    var q: u128 = 0;
    for (0..116) |_| {
        q <<= 1;
        if (rem >= b_sig) {
            rem -= b_sig;
            q |= 1;
        }
        rem <<= 1;
    }
    if (rem != 0) q |= 1;
    return round_pack(q, exp, sign);
}

// ---------------------------------------------------------------- 比较

// compiler-rt 的 __letf2 / __getf2：小于是 -1、等于是 0、大于是 1；有 NaN 时 le 给 1、ge 给 -1（都表示“不成立”）
pub fn compare(a: f128, b: f128, if_unordered: i32) i32 {
    const ar = rep(a);
    const br = rep(b);
    if ((ar & abs_mask) > inf_rep or (br & abs_mask) > inf_rep) return if_unordered;
    if (((ar | br) & abs_mask) == 0) return 0; // +0 和 -0 相等
    const ai = #bit_cast(i128, ar);
    const bi = #bit_cast(i128, br);
    if ((ai & bi) >= 0) { // 至少一个不是负的：按有符号整数比
        return if (ai < bi) -1 else if (ai == bi) 0 else 1;
    }
    return if (ai > bi) -1 else if (ai == bi) 0 else 1; // 都是负的：反过来
}

pub fn unordered(a: f128, b: f128) bool {
    return (rep(a) & abs_mask) > inf_rep or (rep(b) & abs_mask) > inf_rep;
}

// ---------------------------------------------------------------- 和别的浮点互转

// 窄的浮点（尾数 m 位、指数 e 位，位模式放在 u64 的低位）→ f128：都是精确的
pub fn extend(x: u64, m: u32, e: u32) f128 {
    const width = 1 + m + e;
    const src_bias: i32 = ((1 as i32) << ((e - 1) as u5)) - 1;
    const src_min_normal: u64 = (1 as u64) << (m as u6);
    const src_inf: u64 = (((1 as u64) << (e as u6)) - 1) << (m as u6);
    const src_sign: u64 = (1 as u64) << ((width - 1) as u6);
    const a_abs = x & (src_sign - 1);
    var r: u128 = 0;
    if (a_abs -% src_min_normal < src_inf -% src_min_normal) { // 规格化数
        r = shl(a_abs as u128, sig_bits - m) + (((bias - src_bias) as u128) << 112);
    } else if (a_abs >= src_inf) { // 无穷、NaN：尾数原样挪过去（安静位也是）
        r = inf_rep | shl((a_abs & (src_min_normal - 1)) as u128, sig_bits - m);
    } else if (a_abs != 0) { // 非规格化数：在 f128 里是规格化的
        const scale = #clz(a_abs) - #clz(src_min_normal);
        r = shl(a_abs as u128, sig_bits - m + scale) ^ implicit_bit;
        r |= ((bias - src_bias - (scale as i32) + 1) as u128) << 112;
    }
    if (x & src_sign != 0) r |= sign_bit;
    return from_rep(r);
}

// f128 → 窄的浮点（尾数 m 位、指数 e 位），向最近的偶数舍入；结果的位模式放在 u64 的低位
pub fn trunc(a: f128, m: u32, e: u32) u64 {
    const width = 1 + m + e;
    const ar = rep(a);
    const a_abs = ar & abs_mask;
    const dst_bias: i32 = ((1 as i32) << ((e - 1) as u5)) - 1;
    const dst_inf_exp: u64 = ((1 as u64) << (e as u6)) - 1;
    const round_mask = shl(1, sig_bits - m) - 1;
    const halfway = shl(1, sig_bits - m - 1);
    const underflow = ((bias + 1 - dst_bias) as u128) << 112; // 结果最小的规格化数
    const overflow = ((bias + (dst_inf_exp as i32) - dst_bias) as u128) << 112; // 结果的无穷
    var r: u64 = 0;
    if (a_abs -% underflow < a_abs -% overflow) { // 结果是规格化数
        var x = shr(a_abs, sig_bits - m) - (((bias - dst_bias) as u128) << (m as u7));
        const round_bits = a_abs & round_mask;
        if (round_bits > halfway) x += 1;
        if (round_bits == halfway) x += x & 1;
        r = #trunc(u64, x);
    } else if (a_abs > inf_rep) { // NaN：安静的，尾数的高位留下
        const payload = #trunc(u64, shr(a_abs & (quiet_bit - 1), sig_bits - m)) & (((1 as u64) << ((m - 1) as u6)) - 1);
        r = (dst_inf_exp << (m as u6)) | ((1 as u64) << ((m - 1) as u6)) | payload;
    } else if (a_abs >= overflow) {
        r = dst_inf_exp << (m as u6);
    } else { // 结果是非规格化数或者 0
        const shift = (bias - dst_bias + 1 - exponent_of(a_abs)) as u32;
        if (shift <= sig_bits) {
            const d = shr_sticky((ar & sig_mask) | implicit_bit, shift);
            var x = shr(d, sig_bits - m);
            const round_bits = d & round_mask;
            if (round_bits > halfway) x += 1;
            if (round_bits == halfway) x += x & 1;
            r = #trunc(u64, x);
        }
    }
    if (ar & sign_bit != 0) r |= (1 as u64) << ((width - 1) as u6);
    return r;
}

// ---------------------------------------------------------------- 和整数互转

// f128 → 有符号整数（bits 位），向 0 截断；超出范围的饱和（同 compiler-rt），NaN 当成超出
pub fn to_int(a: f128, bits: u32) i128 {
    const ar = rep(a);
    const a_abs = ar & abs_mask;
    const neg = ar & sign_bit != 0;
    const exp = exponent_of(a_abs) - bias;
    if (exp < 0) return 0;
    const max: i128 = if (bits == 128) #bit_cast(i128, ~(0 as u128) >> 1) else (((1 as i128) << ((bits - 1) as u7)) - 1);
    if (exp >= (bits as i32) - 1 or a_abs > inf_rep) {
        if (a_abs > inf_rep) return max;
        // -2^(bits-1) 正好放得下
        if (neg and exp == (bits as i32) - 1 and (a_abs & sig_mask) == 0) return -max - 1;
        return if (neg) -max - 1 else max;
    }
    const sig = (a_abs & sig_mask) | implicit_bit;
    const mag = if (exp < 112) shr(sig, (112 - exp) as u32) else shl(sig, (exp - 112) as u32);
    const v = #bit_cast(i128, mag);
    return if (neg) -v else v;
}

// f128 → 无符号整数（bits 位），向 0 截断；负数是 0、超出范围的饱和
pub fn to_uint(a: f128, bits: u32) u128 {
    const ar = rep(a);
    const a_abs = ar & abs_mask;
    const exp = exponent_of(a_abs) - bias;
    if (ar & sign_bit != 0 or exp < 0) return 0;
    const max: u128 = if (bits == 128) ~(0 as u128) else (((1 as u128) << (bits as u7)) - 1);
    if (exp >= (bits as i32) or a_abs > inf_rep) return max;
    const sig = (a_abs & sig_mask) | implicit_bit;
    return if (exp < 112) shr(sig, (112 - exp) as u32) else shl(sig, (exp - 112) as u32);
}

// 整数 → f128：不超过 113 位的是精确的，再大的向最近的偶数舍入
pub fn from_uint(x: u128, neg: bool) f128 {
    if (x == 0) return from_rep(0);
    const exp: u32 = 127 - #clz(x);
    var r: u128 = 0;
    const biased = ((exp as i32) + bias) as u128;
    if (exp <= 112) {
        r = (x << ((112 - exp) as u7)) ^ implicit_bit;
        r += biased << 112;
    } else {
        const shift = exp - 112;
        const round_bits = x & (shl(1, shift) - 1);
        const half = shl(1, shift - 1);
        r = (shr(x, shift) ^ implicit_bit) + (biased << 112);
        if (round_bits > half) r += 1;
        if (round_bits == half) r += r & 1;
    }
    if (neg) r |= sign_bit;
    return from_rep(r);
}

pub fn from_int(x: i128) f128 {
    const neg = x < 0;
    const mag = if (neg) ~#bit_cast(u128, x) +% 1 else #bit_cast(u128, x); // i128 的最小值也对
    return from_uint(mag, neg);
}

// ---------------------------------------------------------------- 整数次幂（compiler-rt 的 __powitf2）

pub fn powi(a0: f128, b0: i32) f128 {
    const recip = b0 < 0;
    var a = a0;
    var b = b0;
    var r = from_rep((bias as u128) << 112); // 1.0
    while (true) {
        if (b & 1 != 0) r = mul(r, a);
        b = b / 2; // 向 0 截断（同 C）
        if (b == 0) break;
        a = mul(a, a);
    }
    return if (recip) div(from_rep((bias as u128) << 112), r) else r;
}

// ---------------------------------------------------------------- 测试：和 C 运行时自带的（x86_64 的 libgcc / compiler-rt）逐位比

// 位模式一样；NaN 只比是不是 NaN（payload 各家给的不一样）
fn same(x: f128, y: f128) bool {
    const nx = (rep(x) & abs_mask) > inf_rep;
    const ny = (rep(y) & abs_mask) > inf_rep;
    if (nx or ny) return nx and ny;
    return rep(x) == rep(y);
}

// 测试用的输入：特殊值，再加上各种指数（含非规格化、快溢出的）、各种尾数的随机数
fn sample(i: usize, s: *u64) f128 {
    const special = [_]u128{ 0, sign_bit, inf_rep, inf_rep | sign_bit, qnan_rep, (bias as u128) << 112, ((bias as u128) << 112) | sign_bit, 1, sig_mask, implicit_bit, inf_rep - 1, implicit_bit | 1 };
    if (i < special.len) return from_rep(special[i]);
    s.* ^= s.* << 13;
    s.* ^= s.* >> 7;
    s.* ^= s.* << 17;
    const lo = s.*;
    s.* ^= s.* << 13;
    s.* ^= s.* >> 7;
    s.* ^= s.* << 17;
    const hi = s.*;
    var r = ((hi as u128) << 64) | (lo as u128);
    const pick = lo % 8;
    if (pick < 6) { // 多数落在不会溢出的指数上，乘除也测得到
        const e: u128 = (bias as u128) - 300 + ((hi >> 20) % 600);
        r = (r & (sign_bit | sig_mask)) | (e << 112);
    } else if (pick == 6) { // 非规格化
        r &= sign_bit | (sig_mask >> ((hi % 100) as u7));
    }
    return from_rep(r);
}

test "f128 的软件实现：加减乘除和比较，同 C 运行时自带的逐位一样" {
    if (!(builtin.arch == "x86_64")) return; // 对拍要宿主自带的四精度运算
    var s: u64 = 0x9e3779b97f4a7c15;
    var t: u64 = 0x2545f4914f6cdd1d;
    for (0..4000) |i| {
        const a = sample(i % 12 + (if (i < 144) 0 else 12), &s);
        const b = sample((i / 12) % 12 + (if (i < 144) 0 else 12), &t);
        try #expect(same(add(a, b), a + b));
        try #expect(same(sub(a, b), a - b));
        try #expect(same(mul(a, b), a * b));
        try #expect(same(div(a, b), a / b));
        try #expect((compare(a, b, 1) < 0) == (a < b));
        try #expect((compare(a, b, 1) <= 0) == (a <= b));
        try #expect((compare(a, b, -1) > 0) == (a > b));
        try #expect((compare(a, b, 1) == 0) == (a == b));
        try #expect(unordered(a, b) == (a != a or b != b));
    }
}

test "f128 的软件实现：和 f16 / f32 / f64 互转、和整数互转、整数次幂" {
    if (!(builtin.arch == "x86_64")) return;
    var s: u64 = 0x1234567887654321;
    for (0..3000) |i| {
        const a = sample(i, &s);
        const d: f64 = a as f64;
        try #expect(trunc(a, 52, 11) == #bit_cast(u64, d) or d != d);
        try #expect(same(extend(#bit_cast(u64, d), 52, 11), d as f128));
        const f: f32 = a as f32;
        try #expect(#trunc(u32, trunc(a, 23, 8)) == #bit_cast(u32, f) or f != f);
        try #expect(same(extend(#bit_cast(u32, f), 23, 8), f as f128));
        const h: f16 = a as f16;
        try #expect(#trunc(u16, trunc(a, 10, 5)) == #bit_cast(u16, h) or h != h);
        try #expect(same(extend(#bit_cast(u16, h), 10, 5), h as f128));
        // 整数 → f128 → 整数：64 位的是精确的，128 位的大数要舍入（和自带的比）
        const n: i64 = #bit_cast(i64, s);
        const x = from_int(n as i128);
        try #expect(same(x, n as f128) and to_int(x, 64) == (n as i128));
        try #expect(to_uint(x, 64) == (if (n < 0) 0 else (n as u128)));
        const w: i128 = ((n as i128) << 50) + (i as i128);
        try #expect(same(from_int(w), w as f128) and same(from_uint(#bit_cast(u128, w), false), #bit_cast(u128, w) as f128));
        try #expect(to_int(from_int(w), 128) == ((from_int(w)) as i128));
        // 小数向 0 截断
        try #expect(to_int(div(x, from_int(3)), 64) == ((x / 3) as i64));
    }
    const two = from_int(2);
    try #expect(same(powi(two, 10), from_int(1024)) and same(powi(two, -2), from_rep(((bias - 2) as u128) << 112)));
}

import builtin;
