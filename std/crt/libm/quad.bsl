//! f128（IEEE 的四精度）的数学函数。不链 C 库时 LLVM 把 f128 的 #sin 这些换成调 sinf128（x86_64、powerpc64le：long double 不是四精度）
//! 或 sinl（aarch64、riscv64、loongarch64、s390x 的 Linux：long double 就是四精度），这里按目标导出对应的名字。
//! 没有现成的可照（musl 的 ld128 只有一部分，logl 这些直接调 f64 的），自己定的写法：
//! - sqrt、取整：整数运算（sqrt 逐位开方，正确舍入）；
//! - fma：256 位的整数算出精确的 a·b + c，只舍入一次（f80 的 fmal——入口在 x87.<系统>-x86_64.bsl——、没有融合乘加指令的目标上 f64 / f32 的 fma / fmaf 也用它）；
//! - exp / exp2：x = (64k + j)·ln2/64 + r，结果 2^k · 2^(j/64) · e^r，e^r 是到 r^13 的泰勒级数；
//! - log / log2 / log10：x = 2^k · m，c 取 m 附近 1/64 的格，ln m = ln c + 2·atanh((m - c)/(m + c))；
//! - pow：e^(y·ln x)，ln x 用双字算到 2^-130 左右；
//! - sin / cos / tan：|x| > π/4 的都按 Payne–Hanek 约化（2/π 的位和整数尾数做整数乘法，参数多大都一样），泰勒级数；
//! - atan / atan2 / asin / acos：化成 0 ≤ 分子、分母的 atan(分子/分母)，c 取 1/64 的格，atan c + atan((z - c)/(1 + z·c))。
//! 中间量用双字（hi + lo：TwoSum、Dekker 的 TwoProduct）保住多出来的位，结果误差在 1 ulp 以内（vectors.bsl 和 mpmath 对照）。
//! 常数和表在 quad_tables.bsl（tools/gen/libm_quad.py 生成）。浮点异常的标志不管。

import builtin;
import .quad_tables.{
    ln2, ln2_1, ln2_2, ln2_64_1, ln2_64_2, ln2_64_3, inv_ln2_64, inv_ln2, inv_ln10, lg2_1, lg2_2, pi, pi_2
};
import .quad_tables.{exp_c, log_c, sin_c, cos_c, atan_c, exp2_tab, log_tab, atan_tab, two_over_pi};

// ---------------------------------------------------------------- 导出

// x86（x86_64、i686）、powerpc64le 上 long double 不是四精度：LLVM 调带 f128 后缀的
const f128_names = builtin.arch == "x86_64" or builtin.arch == "i686" or builtin.arch == "powerpc64le";

@export(if (f128_names) "sqrtf128" else "sqrtl")
fn sqrt_c(x: f128) f128 {
    return sqrt128(x);
}

@export(if (f128_names) "floorf128" else "floorl")
fn floor_c(x: f128) f128 {
    return floor128(x);
}

@export(if (f128_names) "ceilf128" else "ceill")
fn ceil_c(x: f128) f128 {
    return ceil128(x);
}

@export(if (f128_names) "truncf128" else "truncl")
fn trunc_c(x: f128) f128 {
    return trunc128(x);
}

@export(if (f128_names) "roundf128" else "roundl")
fn round_c(x: f128) f128 {
    return round128(x);
}

@export(if (f128_names) "fmaf128" else "fmal")
fn fma_c(a: f128, b: f128, c: f128) f128 {
    return fma128(a, b, c);
}

// 没有融合乘加指令的目标上（mips64r2，x86_64 的 --cpu=x86-64）LLVM 把 f64 / f32 的 #fma 换成调这两个
@export("fma")
fn fma_c64(a: f64, b: f64, c: f64) f64 {
    return fma_ieee(f64, a, b, c);
}

@export("fmaf")
fn fma_c32(a: f32, b: f32, c: f32) f32 {
    return fma_ieee(f32, a, b, c);
}

@export(if (f128_names) "expf128" else "expl")
fn exp_c_fn(x: f128) f128 {
    return exp128(x);
}

@export(if (f128_names) "exp2f128" else "exp2l")
fn exp2_c(x: f128) f128 {
    return exp2_128(x);
}

@export(if (f128_names) "logf128" else "logl")
fn log_c_fn(x: f128) f128 {
    return log128(x);
}

@export(if (f128_names) "log2f128" else "log2l")
fn log2_c(x: f128) f128 {
    return log2_128(x);
}

@export(if (f128_names) "log10f128" else "log10l")
fn log10_c(x: f128) f128 {
    return log10_128(x);
}

@export(if (f128_names) "powf128" else "powl")
fn pow_c(x: f128, y: f128) f128 {
    return pow128(x, y);
}

@export(if (f128_names) "sinf128" else "sinl")
fn sin_c_fn(x: f128) f128 {
    return sin128(x);
}

@export(if (f128_names) "cosf128" else "cosl")
fn cos_c_fn(x: f128) f128 {
    return cos128(x);
}

@export(if (f128_names) "tanf128" else "tanl")
fn tan_c(x: f128) f128 {
    return tan128(x);
}

// LLVM 在 Linux 上把同一个数的 sin、cos 合成 sincos（GNU 的扩展）
@export(if (f128_names) "sincosf128" else "sincosl")
fn sincos_c(x: f128, s: *f128, c: *f128) void {
    const v = sincos128(x);
    s.* = v[0];
    c.* = v[1];
}

@export(if (f128_names) "asinf128" else "asinl")
fn asin_c(x: f128) f128 {
    return asin128(x);
}

@export(if (f128_names) "acosf128" else "acosl")
fn acos_c(x: f128) f128 {
    return acos128(x);
}

@export(if (f128_names) "atanf128" else "atanl")
fn atan_c_fn(x: f128) f128 {
    return atan128(x);
}

@export(if (f128_names) "atan2f128" else "atan2l")
fn atan2_c(y: f128, x: f128) f128 {
    return atan2_128(y, x);
}

// ---------------------------------------------------------------- 位

const bias: i32 = 16383;
const frac_mask: u128 = (1 << 112) - 1;
const implicit: u128 = 1 << 112;
const exp_mask: u128 = 0x7fff << 112;
const sign_mask: u128 = 1 << 127;
const abs_mask: u128 = sign_mask - 1;

fn bits(x: f128) u128 {
    return #bit_cast(u128, x);
}

fn from(b: u128) f128 {
    return #bit_cast(f128, b);
}

fn field(b: u128) i32 {
    return ((b >> 112) & 0x7fff) as i32;
}

fn is_nan(x: f128) bool {
    return bits(x) & abs_mask > exp_mask;
}

fn fabs(x: f128) f128 {
    return from(bits(x) & abs_mask);
}

fn inf() f128 {
    return from(exp_mask);
}

fn nan() f128 {
    return from(exp_mask | (1 << 111));
}

fn neg_if(x: f128, neg: bool) f128 {
    return if (neg) -x else x;
}

// 2^k（正规数的范围里）
fn pow2(k: i32) f128 {
    return from(((k + bias) as u128) << 112);
}

// x·2^k：分几步乘，每步都是精确的（最后一步到次正规数时舍入一次）
fn scalbn(x: f128, k_in: i32) f128 {
    var y = x;
    var k = k_in;
    while (k > 16000) : (k -= 16000) y *= pow2(16000);
    while (k < -16000) : (k += 16000) y *= pow2(-16000);
    return y * pow2(k);
}

// 正的有限数 v 的指数（次正规数按它真正的大小）：v 在 [2^e, 2^(e+1))
fn ilogb(v: f128) i32 {
    const b = bits(v);
    const f = field(b);
    if (f != 0) return f - bias;
    return 1 - bias - ((#clz(b & frac_mask) as i32) - 15);
}

// 正的正规数 y 乘 2^k：一般只改指数；上溢给无穷，到次正规数时乘 2^-113 舍入一次
fn ldexp(y: f128, k: i32) f128 {
    const b = bits(y);
    const e = field(b) + k;
    if (e >= 0x7fff) return from((b & sign_mask) | exp_mask);
    if (e >= 1) return from((b & ~exp_mask) | ((e as u128) << 112));
    if (e <= -113) return from(b & sign_mask);
    return from((b & ~exp_mask) | (((e + 113) as u128) << 112)) * pow2(-113);
}

fn round_i32(z: f128) i32 {
    return (if (z < 0.0) z - 0.5 else z + 0.5) as i32;
}

// ---------------------------------------------------------------- 双字：值是 h + l，|l| 不超过 h 的半个 ulp

const Dw = struct { h: f128, l: f128 };

fn dw(x: [2]f128) Dw {
    return .{ .h = x[0], .l = x[1] };
}

fn two_sum(a: f128, b: f128) Dw {
    const s = a + b;
    const bb = s - a;
    return .{ .h = s, .l = (a - (s - bb)) + (b - bb) };
}

// |a| ≥ |b|（或 a 是 0）
fn fast_two_sum(a: f128, b: f128) Dw {
    const s = a + b;
    return .{ .h = s, .l = b - (s - a) };
}

// Veltkamp 拆成两个 57 位以内的数（乘起来精确）
fn split(a: f128) Dw {
    const t = 144115188075855873.0 * a; // 2^57 + 1
    const hi = t - (t - a);
    return .{ .h = hi, .l = a - hi };
}

// a·b 的精确值（不上溢、不下溢时）
fn two_prod(a: f128, b: f128) Dw {
    const p = a * b;
    const x = split(a);
    const y = split(b);
    return .{ .h = p, .l = ((x.h * y.h - p) + x.h * y.l + x.l * y.h) + x.l * y.l };
}

fn dw_neg(a: Dw) Dw {
    return .{ .h = -a.h, .l = -a.l };
}

fn dw_add(a: Dw, b: Dw) Dw {
    var s = two_sum(a.h, b.h);
    s.l += a.l + b.l;
    return fast_two_sum(s.h, s.l);
}

fn dw_sub(a: Dw, b: Dw) Dw {
    return dw_add(a, dw_neg(b));
}

fn dw_mul(a: Dw, b: Dw) Dw {
    var p = two_prod(a.h, b.h);
    p.l += a.h * b.l + a.l * b.h;
    return fast_two_sum(p.h, p.l);
}

fn dw_div(a: Dw, b: Dw) Dw {
    const q = a.h / b.h;
    const p = two_prod(q, b.h);
    const r = (((a.h - p.h) - p.l) + a.l - q * b.l) / b.h;
    return fast_two_sum(q, r);
}

// ---------------------------------------------------------------- sqrt、取整

// 正确舍入：尾数 M（113 位）左移成 227 / 228 位的 N（指数凑成偶数），逐位开方得 114 位的 q，最低位是舍入位、余数是粘滞位
// （不会正好在中间：那要 N 是奇数）
pub fn sqrt128(x: f128) f128 {
    const b = bits(x);
    if (b & abs_mask == 0) return x; // ±0
    if (b >> 127 != 0) return if (is_nan(x)) x + x else nan();
    if (b >= exp_mask) return x + x; // +∞、NaN
    var m = b & frac_mask;
    var e: i32 = 0;
    if (field(b) == 0) { // 次正规数：最高位挪到第 112 位
        const s = (#clz(m) as i32) - 15;
        m <<= s as u7;
        e = 1 - bias - 112 - s;
    } else {
        m |= implicit;
        e = field(b) - bias - 112;
    }
    // x = m·2^e；N = m·2^s，e - s 是偶数
    const s: i32 = if ((e - 114) & 1 == 0) 114 else 115;
    var hi = m >> ((128 - s) as u7);
    var lo = m << (s as u7);
    var q: u128 = 0;
    var r: u128 = 0;
    var i: u32 = 0;
    while (i < 128) : (i += 1) { // 每次从 N 的高位拿两位
        r = (r << 2) | (hi >> 126);
        hi = (hi << 2) | (lo >> 126);
        lo <<= 2;
        const t = (q << 2) | 1;
        q <<= 1;
        if (r >= t) {
            r -= t;
            q |= 1;
        }
    }
    var sig = q >> 1;
    if (q & 1 != 0 and (r != 0 or sig & 1 != 0)) sig += 1;
    var exp = (e - s) / 2 + 1 + 112; // 结果 = sig·2^((e-s)/2 + 1)，最高位的指数（e - s 是偶数）
    if (sig >> 113 != 0) {
        sig >>= 1;
        exp += 1;
    }
    return from((((exp + bias) as u128) << 112) | (sig & frac_mask));
}

pub fn trunc128(x: f128) f128 {
    const b = bits(x);
    const e = field(b) - bias;
    if (e >= 112) return x; // 整数、无穷、NaN
    if (e < 0) return from(b & sign_mask);
    const m = frac_mask >> (e as u7);
    if (b & m == 0) return x;
    return from(b & ~m);
}

pub fn floor128(x: f128) f128 {
    const t = trunc128(x);
    return if (x < 0.0 and t != x) t - 1.0 else t;
}

pub fn ceil128(x: f128) f128 {
    const t = trunc128(x);
    return if (x > 0.0 and t != x) t + 1.0 else t;
}

// 四舍五入，正中间的离 0 远（C 的 round）；x - t 是精确的
pub fn round128(x: f128) f128 {
    const t = trunc128(x);
    if (fabs(x - t) >= 0.5) return if (x < 0.0) t - 1.0 else t + 1.0;
    return t;
}

// ---------------------------------------------------------------- fma：256 位的整数

const U256 = struct { hi: u128, lo: u128 };

fn mul_wide(a: u128, b: u128) U256 {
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
    return .{ .hi = p11 + (p01 >> 64) + (p10 >> 64) + (mid >> 64), .lo = (p00 & m) | (mid << 64) };
}

fn clz256(x: U256) u32 {
    return if (x.hi != 0) #clz(x.hi) as u32 else 128 + (#clz(x.lo) as u32);
}

fn shl256(x: U256, n: u32) U256 {
    if (n == 0) return x;
    if (n >= 128) return .{ .hi = x.lo << ((n - 128) as u7), .lo = 0 };
    return .{ .hi = (x.hi << (n as u7)) | (x.lo >> ((128 - n) as u7)), .lo = x.lo << (n as u7) };
}

// 右移，移掉的位不全是 0 时把最低位置 1（粘滞位）
fn shr256_sticky(x: U256, n: u32) U256 {
    if (n == 0) return x;
    if (n >= 256) return .{ .hi = 0, .lo = if (x.hi | x.lo != 0) 1 else 0 };
    var r: U256 = undefined;
    var lost = false;
    if (n >= 128) {
        const s = n - 128;
        r = .{ .hi = 0, .lo = if (s == 0) x.hi else x.hi >> (s as u7) };
        lost = x.lo != 0 or (s != 0 and x.hi << ((128 - s) as u7) != 0);
    } else {
        r = .{ .hi = x.hi >> (n as u7), .lo = (x.lo >> (n as u7)) | (x.hi << ((128 - n) as u7)) };
        lost = x.lo << ((128 - n) as u7) != 0;
    }
    if (lost) r.lo |= 1;
    return r;
}

fn add256(a: U256, b: U256) U256 {
    const lo = a.lo +% b.lo;
    return .{ .hi = a.hi + b.hi + (if (lo < a.lo) 1 else 0), .lo = lo };
}

// a ≥ b
fn sub256(a: U256, b: U256) U256 {
    return .{ .hi = a.hi - b.hi - (if (a.lo < b.lo) 1 else 0), .lo = a.lo -% b.lo };
}

fn ge256(a: U256, b: U256) bool {
    return a.hi > b.hi or (a.hi == b.hi and a.lo >= b.lo);
}

// 有限数：值 = sig·2^exp（sig 可以是 0、不必规格化）
pub const Num = struct { neg: bool, sig: u128, exp: i32 };

// 舍入后的结果：值 = sig·2^exp，sig ≤ 2^p（等于 2^p 是进位了，打包时处理）；sig 是 0 时是 +0 或带符号的 0
pub const Rounded = struct { neg: bool, sig: u128, exp: i32 };

// 有限的 a·b + c（a、b 不是 0）精确算出，舍入一次到 p 位（就近、一样近取偶），指数下限 emin（以下是次正规数）。
// 两个加数都左移到第 253 位起头（留两位给进位）：差的指数不超过 27 时小的那个右移不丢位；更远的移出去的并成粘滞位，
// 那时结果的舍入位远在粘滞位之上，舍入仍是对的
pub fn fma_core(a: Num, b: Num, c: Num, p: u32, emin: i32) Rounded {
    var big = mul_wide(a.sig, b.sig);
    var big_neg = a.neg != b.neg;
    const lz = clz256(big);
    big = shl256(big, lz - 2);
    var big_exp = a.exp + b.exp - ((lz as i32) - 2);
    if (c.sig == 0) return round_to(big, big_exp, big_neg, p, emin);
    var small = U256{ .hi = 0, .lo = c.sig };
    const lzc = clz256(small);
    small = shl256(small, lzc - 2);
    var small_exp = c.exp - ((lzc as i32) - 2);
    var small_neg = c.neg;
    if (small_exp > big_exp) {
        const t = big;
        big = small;
        small = t;
        const te = big_exp;
        big_exp = small_exp;
        small_exp = te;
        const tn = big_neg;
        big_neg = small_neg;
        small_neg = tn;
    }
    small = shr256_sticky(small, (big_exp - small_exp) as u32);
    if (big_neg == small_neg) return round_to(add256(big, small), big_exp, big_neg, p, emin);
    if (ge256(big, small)) {
        const d = sub256(big, small);
        if (d.hi == 0 and d.lo == 0) return .{ .neg = false, .sig = 0, .exp = 0 }; // 正好抵消：+0
        return round_to(d, big_exp, big_neg, p, emin);
    }
    return round_to(sub256(small, big), big_exp, small_neg, p, emin);
}

// r·2^re（r 不是 0）舍入到 p 位；emin 是最小的正规数的指数（以下是次正规数）
fn round_to(r: U256, re: i32, neg: bool, p: u32, emin: i32) Rounded {
    const top = 255 - (clz256(r) as i32);
    const e = top + re; // 值在 [2^e, 2^(e+1))
    const q = (if (e > emin) e else emin) - ((p as i32) - 1); // 舍入到 2^q 的整数倍
    const k = q - re; // 去掉的低位数
    if (k <= 0) return .{ .neg = neg, .sig = shl256(r, (-k) as u32).lo, .exp = q };
    // w = 留下的·4 + 舍入位·2 + 粘滞位
    const w = if (k >= 2) shr256_sticky(r, (k - 2) as u32) else shl256(r, 1);
    var sig = w.lo >> 2;
    const rs = w.lo & 3;
    if (rs > 2 or (rs == 2 and sig & 1 == 1)) sig += 1;
    return .{ .neg = neg, .sig = sig, .exp = q };
}

// IEEE 的二进制格式（f32 / f64 / f128）：sb 是尾数的位数（不算隐含位），eb 是指数的位数；位模式放在 u128 的低位
const Format = struct { sb: u32, eb: u32 };

fn ieee_num(b: u128, fm: Format) Num {
    const fb: i32 = ((1 as i32) << (fm.eb as u5)) - 1;
    const fbias = fb >> 1;
    const f = ((b >> (fm.sb as u7)) as i32) & fb;
    const frac = b & (((1 as u128) << (fm.sb as u7)) - 1);
    return .{
        .neg = (b >> ((fm.sb + fm.eb) as u7)) & 1 != 0,
        .sig = if (f == 0) frac else frac | ((1 as u128) << (fm.sb as u7)),
        .exp = (if (f == 0) 1 else f) - fbias - (fm.sb as i32)
    };
}

fn ieee_pack(r: Rounded, fm: Format) u128 {
    const fb: i32 = ((1 as i32) << (fm.eb as u5)) - 1;
    const s: u128 = if (r.neg) (1 as u128) << ((fm.sb + fm.eb) as u7) else 0;
    if (r.sig == 0) return s;
    var sig = r.sig;
    var q = r.exp;
    if (sig >> ((fm.sb + 1) as u7) != 0) { // 进位到 2^(sb+1)
        sig >>= 1;
        q += 1;
    }
    if (sig >> (fm.sb as u7) == 0) return s | sig; // 次正规数（q 是 emin - sb）
    const f = q + (fm.sb as i32) + (fb >> 1);
    if (f >= fb) return s | ((fb as u128) << (fm.sb as u7));
    return s | ((f as u128) << (fm.sb as u7)) | (sig & (((1 as u128) << (fm.sb as u7)) - 1));
}

const quad_format = Format{ .sb = 112, .eb = 15 };

fn num128(b: u128) Num {
    return ieee_num(b, quad_format);
}

fn pack128(r: Rounded) f128 {
    return from(ieee_pack(r, quad_format));
}

pub fn fma128(a: f128, b: f128, c: f128) f128 {
    const ba = bits(a);
    const bb = bits(b);
    const bc = bits(c);
    // 积是无穷、NaN 或者 0：积本身是精确的，照常算就对；c 是无穷或 NaN（积有限）：就是 c
    if (field(ba) == 0x7fff or field(bb) == 0x7fff or ba & abs_mask == 0 or bb & abs_mask == 0) return a * b + c;
    if (field(bc) == 0x7fff) return c + c;
    return pack128(fma_core(num128(ba), num128(bb), num128(bc), 113, -16382));
}

// f32 / f64：同 fma128，按各自的格式
fn fma_ieee(F: type, a: F, b: F, c: F) F {
    const R = #Int(.unsigned, #bits(F));
    const fm = if (F == f32) Format{ .sb = 23, .eb = 8 } else Format{ .sb = 52, .eb = 11 };
    const top: u128 = ((1 as u128) << (fm.eb as u7)) - 1;
    const ba = #bit_cast(R, a) as u128;
    const bb = #bit_cast(R, b) as u128;
    const bc = #bit_cast(R, c) as u128;
    const abs = ((1 as u128) << ((fm.sb + fm.eb) as u7)) - 1;
    const special = (ba >> (fm.sb as u7)) & top == top or (bb >> (fm.sb as u7)) & top == top;
    if (special or ba & abs == 0 or bb & abs == 0) return a * b + c;
    if ((bc >> (fm.sb as u7)) & top == top) return c + c;
    const emin = 2 - ((1 as i32) << ((fm.eb - 1) as u5)); // 1 - bias
    const r = ieee_pack(fma_core(ieee_num(ba, fm), ieee_num(bb, fm), ieee_num(bc, fm), fm.sb + 1, emin), fm);
    return #bit_cast(F, #trunc(R, r));
}

// f80 的 fma（x87 没有融合乘加）：fmal 按 C 的约定接进来在 x87.linux-x86_64.bsl / x87.windows-x86_64.bsl，
// 这里只用整数：参数、结果是 f80 的 10 字节；返回 r（mingw 上 rax 要是结果的地址）
export fn bs_fma80(r: *[16]u8, a: *const [16]u8, b: *const [16]u8, c: *const [16]u8) *[16]u8 {
    const v = fma80(load80(a), load80(b), load80(c));
    var i: usize = 0;
    while (i < 10) : (i += 1) r[i] = ((v >> ((8 * i) as u7)) & 0xff) as u8;
    return r;
}

fn load80(p: *const [16]u8) u128 {
    var v: u128 = 0;
    var i: usize = 10;
    while (i > 0) {
        i -= 1;
        v = (v << 8) | (p[i] as u128);
    }
    return v;
}

const mant80: u128 = 0xffff_ffff_ffff_ffff;
const nan80: u128 = (0x7fff << 64) | 0xc000_0000_0000_0000;

fn field80(x: u128) i32 {
    return ((x >> 64) & 0x7fff) as i32;
}

fn nan80_of(x: u128) bool {
    return field80(x) == 0x7fff and (x & (mant80 >> 1)) != 0; // 显式的整数位以外不全是 0
}

fn inf80_of(x: u128) bool {
    return field80(x) == 0x7fff and (x & (mant80 >> 1)) == 0;
}

fn zero80_of(x: u128) bool {
    return field80(x) != 0x7fff and x & mant80 == 0;
}

fn num80(x: u128) Num {
    const f = field80(x);
    return .{ .neg = x >> 79 != 0, .sig = x & mant80, .exp = (if (f == 0) 1 else f) - bias - 63 };
}

// 尾数有显式的整数位：次正规数舍入进位到 2^63 时就是最小的正规数（指数 1）
fn pack80(r: Rounded) u128 {
    const s: u128 = if (r.neg) 1 << 79 else 0;
    if (r.sig == 0) return s;
    var sig = r.sig;
    var q = r.exp;
    if (sig >> 64 != 0) {
        sig >>= 1;
        q += 1;
    }
    if (sig >> 63 == 0) return s | sig;
    const f = q + 63 + bias;
    if (f >= 0x7fff) return s | (0x7fff << 64) | (1 << 63);
    return s | ((f as u128) << 64) | sig;
}

fn fma80(a: u128, b: u128, c: u128) u128 {
    if (nan80_of(a)) return a | (1 << 62);
    if (nan80_of(b)) return b | (1 << 62);
    if (nan80_of(c)) return c | (1 << 62);
    const sp = (a ^ b) & (1 << 79);
    if (inf80_of(a) or inf80_of(b)) {
        if (zero80_of(a) or zero80_of(b)) return nan80; // ∞ × 0
        if (inf80_of(c) and c & (1 << 79) != sp) return nan80; // ∞ - ∞
        return sp | (0x7fff << 64) | (1 << 63);
    }
    if (inf80_of(c)) return c;
    if (zero80_of(a) or zero80_of(b)) { // 积是精确的 ±0
        if (zero80_of(c)) return sp & c & (1 << 79); // 两个都是 -0 才是 -0
        return c;
    }
    return pack80(fma_core(num80(a), num80(b), num80(c), 64, -16382));
}

// ---------------------------------------------------------------- exp

// e^(n·ln2/64 + r)，|r| ≤ ln2/128 多一点：2^(n/64) 查表、e^r - 1 是泰勒级数
fn exp_core(n: i32, r: Dw) f128 {
    var q = exp_c[exp_c.len - 1];
    var i = exp_c.len - 1;
    while (i > 0) {
        i -= 1;
        q = q * r.h + exp_c[i];
    }
    const p = fast_two_sum(r.h, r.h * r.h * q + (r.l + r.l * r.h)); // e^r - 1
    const t = exp2_tab[(n & 63) as usize];
    const y = t[0] + (t[0] * p.h + (t[0] * p.l + t[1] + t[1] * p.h)); // 2^(j/64)·(1 + p)
    return ldexp(y, n >> 6);
}

// e^(h + l)：h 过了上溢、下溢的界直接给结果
fn exp_dw(x: Dw) f128 {
    if (x.h > 11357.0) return inf();
    if (x.h < -11434.0) return 0.0;
    if (field(bits(x.h)) < bias - 115) return 1.0 + x.h;
    const n = round_i32(x.h * inv_ln2_64);
    const nf = n as f128;
    var r = two_sum(x.h - nf * ln2_64_1, -(nf * ln2_64_2)); // 前两段乘出来精确、减出来也精确
    r.l += x.l - nf * ln2_64_3;
    return exp_core(n, fast_two_sum(r.h, r.l));
}

pub fn exp128(x: f128) f128 {
    if (is_nan(x)) return x + x;
    return exp_dw(.{ .h = x, .l = 0.0 });
}

pub fn exp2_128(x: f128) f128 {
    if (is_nan(x)) return x + x;
    if (x >= 16384.0) return inf();
    if (x <= -16495.0) return 0.0; // 最小的次正规数的一半以下
    if (field(bits(x)) < bias - 115) return 1.0 + x;
    const n = round_i32(x * 64.0);
    const f = x - (n as f128) * 0.015625; // 精确
    var r = two_prod(f, ln2[0]);
    r.l += f * ln2[1];
    return exp_core(n, fast_two_sum(r.h, r.l));
}

// ---------------------------------------------------------------- log

// 正的有限数 x：ln x = k·ln2 + m（m 是双字）
const LogParts = struct { k: i32, m: Dw };

fn log_parts(x: f128) LogParts {
    var b = bits(x);
    var k: i32 = 0;
    if (field(b) == 0) { // 次正规数先乘 2^113
        b = bits(x * pow2(113));
        k = -113;
    }
    k += field(b) - bias;
    var m = from((b & frac_mask) | ((bias as u128) << 112)); // [1, 2)
    var j = round_i32((m - 1.0) * 64.0);
    if (j == 64) { // 靠近 2 的折到靠近 1 的这边：x 略小于 2 的幂时不会两个大数相减
        k += 1;
        m *= 0.5;
        j = 0;
    }
    const c = 1.0 + (j as f128) * 0.015625;
    const s = dw_div(.{ .h = m - c, .l = 0.0 }, two_sum(m, c)); // m - c 是精确的，|s| ≤ 1/256
    const z = s.h * s.h;
    var poly = log_c[log_c.len - 1];
    var i = log_c.len - 1;
    while (i > 0) {
        i -= 1;
        poly = poly * z + log_c[i];
    }
    const tail = 2.0 * s.h * z * poly;
    return .{ .k = k, .m = dw_add(dw(log_tab[j as usize]), .{ .h = 2.0 * s.h, .l = 2.0 * s.l + tail }) };
}

// 负数、0、无穷、NaN 的结果；正的有限数给 null
fn log_special(x: f128) ?f128 {
    const b = bits(x);
    if (is_nan(x)) return x + x;
    if (b & abs_mask == 0) return -inf();
    if (b >> 127 != 0) return nan();
    if (b == exp_mask) return x;
    return null;
}

// ln x 的双字（pow 用）
fn log_dw(x: f128) Dw {
    const p = log_parts(x);
    const kf = p.k as f128;
    return dw_add(.{ .h = kf * ln2_1, .l = kf * ln2_2 }, p.m); // k·ln2 的第一段乘出来精确
}

pub fn log128(x: f128) f128 {
    if (log_special(x)) |r| return r;
    return log_dw(x).h;
}

pub fn log2_128(x: f128) f128 {
    if (log_special(x)) |r| return r;
    const p = log_parts(x);
    return dw_add(.{ .h = p.k as f128, .l = 0.0 }, dw_mul(p.m, dw(inv_ln2))).h;
}

pub fn log10_128(x: f128) f128 {
    if (log_special(x)) |r| return r;
    const p = log_parts(x);
    const kf = p.k as f128;
    return dw_add(.{ .h = kf * lg2_1, .l = kf * lg2_2 }, dw_mul(p.m, dw(inv_ln10))).h;
}

// ---------------------------------------------------------------- pow

// 0：不是整数，1：奇数，2：偶数（包括大到没有小数位的、无穷）
fn int_class(y: f128) u32 {
    const b = bits(y);
    const e = field(b) - bias;
    if (e < 0) return 0;
    if (e >= 113) return 2;
    const sig = (b & frac_mask) | implicit;
    const n = 112 - e; // 小数的位数
    if (n > 0 and sig & ((1 << (n as u7)) - 1) != 0) return 0;
    return if ((sig >> (n as u7)) & 1 == 1) 1 else 2;
}

// 特殊值照 C99 的附录 F.9.4.4
pub fn pow128(x: f128, y: f128) f128 {
    const bx = bits(x);
    const by = bits(y);
    if (by & abs_mask == 0) return 1.0; // y 是 ±0，x 是 NaN 也是
    if (bx == bits(1.0)) return 1.0; // x 是 +1，y 是 NaN 也是
    if (is_nan(x) or is_nan(y)) return x + y;
    const ax = fabs(x);
    const neg = bx >> 127 != 0;
    if (by & abs_mask == exp_mask) { // y 是 ±∞
        if (ax == 1.0) return 1.0;
        return if ((ax < 1.0) == (y > 0.0)) 0.0 else inf();
    }
    const odd = int_class(y) == 1;
    if (bx & abs_mask == 0) return neg_if(if (y < 0.0) inf() else 0.0, neg and odd); // ±0
    if (bx & abs_mask == exp_mask) return neg_if(if (y < 0.0) 0.0 else inf(), neg and odd); // ±∞
    if (neg and int_class(y) == 0) return nan();
    // |x|^y = e^(y·ln|x|)：ln|x| 的双字到 2^-130 左右，y·ln|x| 最大一万出头，误差放大以后还在 1 ulp 以内
    const l = log_dw(ax);
    const ph = y * l.h;
    var r: f128 = 0.0;
    if (ph > 11400.0) {
        r = inf();
    } else if (ph >= -11500.0) { // |y| 这时不超过 2^127 左右：拆开乘不上溢
        var e = two_prod(y, l.h);
        e.l += y * l.l;
        r = exp_dw(fast_two_sum(e.h, e.l));
    }
    return neg_if(r, neg and odd);
}

// ---------------------------------------------------------------- sin、cos、tan

// sin r，|r| ≤ π/4 多一点：r + r³·P(r²)，加上 rl·cos r ≈ rl·(1 - r²/2)
fn k_sin(r: Dw) Dw {
    const z = r.h * r.h;
    var poly = sin_c[sin_c.len - 1];
    var i = sin_c.len - 1;
    while (i > 0) {
        i -= 1;
        poly = poly * z + sin_c[i];
    }
    return fast_two_sum(r.h, r.h * z * poly + (r.l - r.l * z * 0.5));
}

// cos r = 1 - r²/2 + r⁴·P(r²) - rh·rl：r² 用精确的积，1 - r²/2 的舍入误差补回去
fn k_cos(r: Dw) Dw {
    const sq = two_prod(r.h, r.h);
    const hz = 0.5 * sq.h;
    const w = 1.0 - hz;
    const z = sq.h;
    var poly = cos_c[cos_c.len - 1];
    var i = cos_c.len - 1;
    while (i > 0) {
        i -= 1;
        poly = poly * z + cos_c[i];
    }
    return fast_two_sum(w, (((1.0 - w) - hz) - 0.5 * sq.l) + (z * z * poly - r.h * r.l));
}

const Reduced = struct { n: u32, r: Dw };

// 2/π 的二进制小数的第 i0 … i0+383 位（第 1 位是小数点后第一位）：低位的格在前
fn two_over_pi_window(i0: i32) [6]u64 {
    var w: [6]u64 = undefined;
    var t: usize = 0;
    while (t < 6) : (t += 1) {
        const start = (i0 - 1) as usize + 64 * t;
        const wi = start / 64;
        const s = start % 64;
        const hi = two_over_pi[wi];
        w[5 - t] = if (s == 0) hi else (hi << (s as u6)) | (two_over_pi[wi + 1] >> ((64 - s) as u6));
    }
    return w;
}

// 八格的大整数里第 pos 位起的 64 位（pos 可以是负的：那些位当 0）
fn bits64_at(p: *const [8]u64, pos: i32) u64 {
    if (pos <= -64 or pos >= 512) return 0;
    if (pos < 0) return p[0] << ((-pos) as u6);
    const wi = (pos / 64) as usize;
    const s = (pos % 64) as u32;
    const lo = p[wi] >> (s as u6);
    if (s == 0 or wi + 1 >= 8) return lo;
    return lo | (p[wi + 1] << ((64 - s) as u6));
}

// 第 pos 位起的 count 位（count ≤ 128）
fn window(p: *const [8]u64, pos: i32, count: u32) u128 {
    const v = (bits64_at(p, pos) as u128) | ((bits64_at(p, pos + 64) as u128) << 64);
    return if (count >= 128) v else v & (((1 as u128) << (count as u7)) - 1);
}

// Payne–Hanek：|x| = M·2^e（M 是 113 位的整数），x·2/π mod 4 只要 2/π 从第 e-1 位起的那些位（更高的位乘出来是 4 的倍数）：
// 取 384 位 W，M·W 是 497 位以内的整数，小数点在第 sh 位；整数部分的低两位是象限 n，小数部分过了 1/2 时 n + 1、取 1 - 小数。
// W 截掉的部分带来的误差在 2^-269 以下（小数部分最接近 0 的情形远大于它）。r = 小数·π/2，双字
fn reduce(x: f128) Reduced {
    const b = bits(x) & abs_mask;
    const e = field(b) - bias - 112;
    const m = (b & frac_mask) | implicit;
    const i0: i32 = if (e - 1 >= 1) e - 1 else 1;
    const sh: i32 = i0 + 383 - e;
    const w = two_over_pi_window(i0);
    var p = [8]u64{ 0, 0, 0, 0, 0, 0, 0, 0 };
    const ms = [2]u64{ (m & 0xffff_ffff_ffff_ffff) as u64, (m >> 64) as u64 };
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        var carry: u128 = 0;
        var j: usize = 0;
        while (j < 6) : (j += 1) {
            const cur = (ms[i] as u128) * (w[j] as u128) + (p[i + j] as u128) + carry;
            p[i + j] = (cur & 0xffff_ffff_ffff_ffff) as u64;
            carry = cur >> 64;
        }
        p[i + 6] = carry as u64;
    }
    var n = (window(&p, sh, 2) as u32) & 3;
    // 小数部分（第 sh 位以下）
    var f = p;
    var k: usize = 0;
    while (k < 8) : (k += 1) {
        const lo_bit = (k * 64) as i32;
        if (lo_bit >= sh) {
            f[k] = 0;
        } else if (lo_bit + 64 > sh) {
            f[k] &= (1 << ((sh - lo_bit) as u6)) - 1;
        }
    }
    const upper = window(&f, sh - 1, 1) != 0;
    if (upper) { // 小数 ≥ 1/2：取 1 - 小数（按 sh 位的补码），象限进一
        n = (n + 1) & 3;
        var carry: u64 = 1;
        k = 0;
        while (k < 8) : (k += 1) {
            const lo_bit = (k * 64) as i32;
            if (lo_bit >= sh) break;
            var v = ~f[k];
            if (lo_bit + 64 > sh) v &= (1 << ((sh - lo_bit) as u6)) - 1;
            const s = v +% carry;
            carry = if (s < v) 1 else 0;
            f[k] = s;
        }
    }
    // 小数的最高位，往下取 226 位拆成两段（各 113 位，转成 f128 都是精确的）
    var top: i32 = -1;
    k = 8;
    while (k > 0) {
        k -= 1;
        if (f[k] != 0) {
            top = (k * 64) as i32 + 63 - (#clz(f[k]) as i32);
            break;
        }
    }
    var r = Dw{ .h = 0.0, .l = 0.0 };
    if (top >= 0) {
        const fh = scalbn(window(&f, top - 112, 113) as f128, top - 112 - sh);
        const fl = scalbn(window(&f, top - 225, 113) as f128, top - 225 - sh);
        var pr = two_prod(fh, pi_2[0]);
        pr.l += fh * pi_2[1] + fl * pi_2[0];
        r = fast_two_sum(pr.h, pr.l);
        if (upper) r = dw_neg(r);
    }
    if (bits(x) >> 127 != 0) return .{ .n = (4 - n) & 3, .r = dw_neg(r) };
    return .{ .n = n, .r = r };
}

const pi_4: f128 = 0.7853981633974483096156608458198757210493;

// sin、cos 一起：[sin, cos] 的双字
fn sin_cos(x: f128) [2]Dw {
    if (fabs(x) <= pi_4) {
        const r = Dw{ .h = x, .l = 0.0 };
        return .{ k_sin(r), k_cos(r) };
    }
    const rd = reduce(x);
    const s = k_sin(rd.r);
    const c = k_cos(rd.r);
    return switch (rd.n) {
        0 => .{ s, c },
        1 => .{ c, dw_neg(s) },
        2 => .{ dw_neg(s), dw_neg(c) },
        else => .{ dw_neg(c), s },
    };
}

pub fn sin128(x: f128) f128 {
    if (bits(x) & abs_mask >= exp_mask) return x - x; // ±∞、NaN
    if (field(bits(x)) < bias - 57) return x; // |x| < 2^-56：x - x³/6 舍入后是 x
    return sin_cos(x)[0].h;
}

pub fn cos128(x: f128) f128 {
    if (bits(x) & abs_mask >= exp_mask) return x - x;
    if (field(bits(x)) < bias - 57) return 1.0;
    return sin_cos(x)[1].h;
}

pub fn tan128(x: f128) f128 {
    if (bits(x) & abs_mask >= exp_mask) return x - x;
    if (field(bits(x)) < bias - 57) return x;
    const v = sin_cos(x);
    return dw_div(v[0], v[1]).h;
}

pub fn sincos128(x: f128) [2]f128 {
    if (bits(x) & abs_mask >= exp_mask) return .{ x - x, x - x };
    if (field(bits(x)) < bias - 57) return .{ x, 1.0 };
    const v = sin_cos(x);
    return .{ v[0].h, v[1].h };
}

// ---------------------------------------------------------------- atan、atan2、asin、acos

// atan z，0 ≤ z ≤ 1 多一点：c = j/64 离 z 最近，atan z = atan c + atan u，u = (z - c)/(1 + z·c)，|u| ≤ 1/128
fn atan_unit(z: Dw) Dw {
    const j = round_i32(z.h * 64.0);
    const c = (j as f128) * 0.015625;
    const num = two_sum(z.h - c, z.l); // z.h - c 是精确的
    const zc = two_prod(z.h, c);
    var den = two_sum(1.0, zc.h);
    den.l += zc.l + z.l * c;
    const u = dw_div(num, fast_two_sum(den.h, den.l));
    const uz = u.h * u.h;
    var poly = atan_c[atan_c.len - 1];
    var i = atan_c.len - 1;
    while (i > 0) {
        i -= 1;
        poly = poly * uz + atan_c[i];
    }
    return dw_add(dw(atan_tab[j as usize]), fast_two_sum(u.h, u.h * uz * poly + u.l));
}

// atan(n/d)，n、d ≥ 0 有限、不全是 0：在 [0, π/2]；分子大的取 π/2 - atan(d/n)
fn angle(n: Dw, d: Dw) Dw {
    if (n.h <= d.h) return atan_unit(dw_div(n, d));
    return dw_sub(dw(pi_2), atan_unit(dw_div(d, n)));
}

pub fn atan128(x: f128) f128 {
    if (is_nan(x)) return x + x;
    const e = field(bits(x));
    if (e < bias - 57) return x; // x - x³/3 舍入后是 x
    const neg = bits(x) >> 127 != 0;
    if (e >= bias + 115) return neg_if(pi_2[0], neg); // π/2 - 1/x：1/x 不到 π/2 的半个 ulp（含 ±∞）
    return neg_if(angle(.{ .h = fabs(x), .l = 0.0 }, .{ .h = 1.0, .l = 0.0 }).h, neg);
}

// 特殊值照 C99 的附录 F.9.1.4；一般的同乘 2^-ex（只看比值），差的数量级太大的直接给结果
pub fn atan2_128(y: f128, x: f128) f128 {
    if (is_nan(x) or is_nan(y)) return x + y;
    const yneg = bits(y) >> 127 != 0;
    const xneg = bits(x) >> 127 != 0;
    const ay = fabs(y);
    const ax = fabs(x);
    const zero = Dw{ .h = 0.0, .l = 0.0 };
    var r = zero;
    if (bits(ay) == 0) {
        r = if (xneg) dw(pi) else zero;
    } else if (bits(ax) == 0) {
        r = dw(pi_2);
    } else if (bits(ay) == exp_mask) {
        if (bits(ax) == exp_mask) {
            const q = Dw{ .h = pi[0] * 0.25, .l = pi[1] * 0.25 }; // π/4
            r = if (xneg) dw_add(q, dw(pi_2)) else q;
        } else {
            r = dw(pi_2);
        }
    } else if (bits(ax) == exp_mask) {
        r = if (xneg) dw(pi) else zero;
    } else {
        const ey = ilogb(ay);
        const ex = ilogb(ax);
        if (ey - ex > 116) {
            r = dw(pi_2);
        } else if (ex - ey > 116) {
            if (!xneg) return neg_if(ay / ax, yneg); // atan t = t - t³/3：t 不到 2^-115，就是正确舍入的商
            r = dw(pi);
        } else {
            r = angle(.{ .h = scalbn(ay, -ex), .l = 0.0 }, .{ .h = scalbn(ax, -ex), .l = 0.0 });
            if (xneg) r = dw_sub(dw(pi), r);
        }
    }
    return neg_if(r.h, yneg);
}

// 1 - a²，0 ≤ a < 1（双字）：a ≥ 1/2 时按 (1 - a)(1 + a)，1 - a 是精确的
fn one_minus_sq(a: f128) Dw {
    if (a >= 0.5) {
        const d = 1.0 - a;
        const s = two_sum(1.0, a);
        var p = two_prod(d, s.h);
        p.l += d * s.l;
        return fast_two_sum(p.h, p.l);
    }
    const sq = two_prod(a, a);
    var r = two_sum(1.0, -sq.h);
    r.l -= sq.l;
    return fast_two_sum(r.h, r.l);
}

fn sqrt_dw(w: Dw) Dw {
    const s = sqrt128(w.h);
    const sq = two_prod(s, s);
    return fast_two_sum(s, ((w.h - sq.h) - sq.l + w.l) / (2.0 * s));
}

pub fn asin128(x: f128) f128 {
    if (is_nan(x)) return x + x;
    const ax = fabs(x);
    if (ax > 1.0) return nan();
    if (field(bits(x)) < bias - 57) return x; // x + x³/6 舍入后是 x
    const neg = bits(x) >> 127 != 0;
    if (ax == 1.0) return neg_if(pi_2[0], neg);
    return neg_if(angle(.{ .h = ax, .l = 0.0 }, sqrt_dw(one_minus_sq(ax))).h, neg);
}

pub fn acos128(x: f128) f128 {
    if (is_nan(x)) return x + x;
    const ax = fabs(x);
    if (ax > 1.0) return nan();
    if (x == 1.0) return 0.0;
    if (x == -1.0) return pi[0];
    var r = angle(sqrt_dw(one_minus_sq(ax)), .{ .h = ax, .l = 0.0 });
    if (x < 0.0) r = dw_sub(dw(pi), r);
    return r.h;
}

// ---------------------------------------------------------------- 测试

import .vectors; // 单独读进来（运行时的模块）时看不见同一个文件夹的名字：显式导入

// 差不过 1 ulp（同号，或者都是 NaN）
fn near128(got: f128, want: f128) bool {
    if (is_nan(want)) return is_nan(got);
    const a = bits(got);
    const b = bits(want);
    if (a == b) return true;
    if (a >> 127 != b >> 127) return a & abs_mask == 0 and b & abs_mask == 0;
    const d = if (a > b) a - b else b - a;
    return d <= 1;
}

fn check1(f: *fn (f128) f128, cases: []const [2]u128) !void {
    for c in cases {
        const got = f(from(c[0]));
        try #expect(near128(got, from(c[1])));
    }
}

fn check2(f: *fn (f128, f128) f128, cases: []const [3]u128) !void {
    for c in cases {
        const got = f(from(c[0]), from(c[1]));
        try #expect(near128(got, from(c[2])));
    }
}

test "f128 的数学函数：和 mpmath 算的正确舍入的结果差不过 1 ulp" {
    try check1(sqrt128, &vectors.sqrt_f128);
    try check1(exp128, &vectors.exp_f128);
    try check1(exp2_128, &vectors.exp2_f128);
    try check1(log128, &vectors.log_f128);
    try check1(log2_128, &vectors.log2_f128);
    try check1(log10_128, &vectors.log10_f128);
    try check1(sin128, &vectors.sin_f128);
    try check1(cos128, &vectors.cos_f128);
    try check1(tan128, &vectors.tan_f128);
    try check1(atan128, &vectors.atan_f128);
    try check1(asin128, &vectors.asin_f128);
    try check1(acos128, &vectors.acos_f128);
    try check2(atan2_128, &vectors.atan2_f128);
    try check2(pow128, &vectors.pow_f128);
}

test "f128 的 fma：精确的 a·b + c 只舍入一次" {
    for c in vectors.fma_f128 {
        try #expect(bits(fma128(from(c[0]), from(c[1]), from(c[2]))) == c[3]);
    }
}

test "f80 的 fma（位模式）：(1 + 2^-40)(1 - 2^-40) - 1 = -2^-80，分开算是 0" {
    const one: u128 = (0x3fff << 64) | (1 << 63);
    const a = (0x3fff << 64) | (1 << 63) | (1 << 23);
    const b = (0x3ffe << 64) | (mant80 - ((1 << 24) - 1)); // 2^64 - 2^24 的尾数
    try #expect(fma80(a, b, one | (1 << 79)) == (1 << 79) | ((0x3fff - 80) << 64) | (1 << 63));
    try #expect(fma80(one, 0, one | (1 << 79)) == one | (1 << 79)); // 1·0 + (-1) = -1
    try #expect(fma80(one, one, one | (1 << 79)) == 0); // 1·1 - 1：正好抵消是 +0
}

// f64 / f32 的 fma 和 x86_64 的硬件融合乘加（x86-64-v3 起有）逐位比：随机的位模式，一半让 c 是 -a·b（抵消）、指数各种大小（含次正规数）
test "f64 / f32 的 fma：和硬件的融合乘加逐位一样" {
    if (!(builtin.arch == "x86_64")) return;
    var st: u64 = 0x9E3779B97F4A7C15;
    var i: u32 = 0;
    while (i < 20000) : (i += 1) {
        const a = #bit_cast(f64, next_bits(&st));
        const b = #bit_cast(f64, next_bits(&st));
        var c = #bit_cast(f64, next_bits(&st));
        if (i % 2 == 0) c = -(a * b); // fma 给出的是 a·b 的舍入误差
        const want = #fma(a, b, c);
        const got = fma_ieee(f64, a, b, c);
        try #expect(#bit_cast(u64, got) == #bit_cast(u64, want) or (got != got and want != want));
        const a32 = a as f32;
        const b32 = b as f32;
        const c32 = c as f32;
        const want32 = #fma(a32, b32, c32);
        const got32 = fma_ieee(f32, a32, b32, c32);
        try #expect(#bit_cast(u32, got32) == #bit_cast(u32, want32) or (got32 != got32 and want32 != want32));
    }
    const e30: f64 = 9.31322574615478515625e-10; // 2^-30
    try #expect(fma_ieee(f64, 1.0 + e30, 1.0 - e30, -1.0) == -(e30 * e30));
}

// 测试用的位模式：xorshift，指数挑成几档（常见的、很大很小的、次正规数）
fn next_bits(st: *u64) u64 {
    var x = st.*;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    st.* = x;
    const exp: u64 = switch (x % 4) {
        0 => 0x3ff + (x >> 20) % 64 - 32,
        1 => (x >> 20) % 0x7ff,
        2 => 0,
        else => 0x3ff + (x >> 20) % 8 - 4,
    };
    return (x & 0x800f_ffff_ffff_ffff) | (exp << 52);
}

test "f128 的取整和特殊值" {
    try #expect(floor128(-1.5) == -2.0 and ceil128(-1.5) == -1.0 and trunc128(-1.7) == -1.0);
    try #expect(round128(2.5) == 3.0 and round128(-2.5) == -3.0 and round128(from(bits(0.5) - 1)) == 0.0); // 0.5 的前一个数
    try #expect(bits(floor128(-0.0)) == sign_mask and bits(ceil128(-0.5)) == sign_mask);
    try #expect(sqrt128(4.0) == 2.0 and is_nan(sqrt128(-1.0)) and sqrt128(inf()) == inf());
    try #expect(exp128(0.0) == 1.0
        and exp2_128(10.0) == 1024.0
        and log2_128(1024.0) == 10.0
        and log10_128(1000.0) == 3.0);
    try #expect(log128(1.0) == 0.0 and log128(0.0) == -inf() and is_nan(log128(-1.0)));
    try #expect(pow128(2.0, 10.0) == 1024.0
        and pow128(-2.0, 3.0) == -8.0
        and is_nan(pow128(-8.0, 0.5))
        and pow128(0.0, -1.0) == inf());
    try #expect(pow128(nan(), 0.0) == 1.0 and pow128(1.0, nan()) == 1.0 and pow128(-1.0, inf()) == 1.0);
    try #expect(sin128(0.0) == 0.0 and cos128(0.0) == 1.0 and is_nan(sin128(inf())));
    try #expect(atan2_128(0.0, -1.0) == pi[0] and atan2_128(1.0, 0.0) == pi_2[0] and atan128(inf()) == pi_2[0]);
    try #expect(asin128(1.0) == pi_2[0] and acos128(-1.0) == pi[0] and acos128(1.0) == 0.0);
}
