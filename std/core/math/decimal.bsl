//*
十进制 d64 / d128 / d256 / d512 的运算（syntax.md 第 2 节，数的类型 ③）。类型是语言内建的：运算符、转换、插值由检查器换成调这里的
泛型函数（文件末尾的 add / cmp / write 这些，T 是 d64 / d128 / d256 / d512）；它们把值按位模式交给 *_bits（U 是同样宽的 uN：d64 是 u64……）。
核心按位模式算、按宽度写成泛型（四种宽度一份代码）；*_bits 也能直接拿 uN 用（测试就这样对的）。

样子（自己定的）：N 位里低 N - 8 位是系数（不带符号的整数），往上 7 位是小数位数 s（0 … 127），最高位是符号；值 = ±系数 × 10^-s。
系数最大 2^(N-8) - 1：d64 / d128 / d256 / d512 是 16 / 36 / 74 / 151 位有效数字（再多一位只有一部分值放得下）。0 的符号位总是 0。

运算的规矩（自己定的，照 C# 的 decimal：同样是系数 + 小数位数 + 符号）：
  + -：结果的小数位数是两边大的那个；装不下时从末尾去掉几位（就近、一样近取偶，只舍入一次），整数部分都装不下是溢出。
  *：精确的积，小数位数是两边的和；装不下（或者小数位数超过 127）时同上去掉末尾的几位。
  /：精确的商是有限小数、放得下时取最短的写法（6.00 / 3 是 2，1 / 4 是 0.25）；不然按放得下的最多位舍入（1 / 3 是 0.333…，有效数字占满）。
  %：a - trunc(a / b) × b，精确（同 C#，余数和被除数同号）。
  比较按值（2.50 == 2.5）；写出来带上自己的小数位数（2.50 写 2.50）。
  溢出、除以 0：debug、release 两档都停（panic）；checked_* 给 null。
*//

import std.core.io;
import std.core.fmt;
import std.core.fmt.ryu;

pub const max_scale: u32 = 127;

// ---------------------------------------------------------------- 拆开、拼起来

// 系数最大是多少
pub fn max_coef(U: type) U {
    return ((1 as U) << (#bits(U) - 8)) - 1;
}

pub fn is_neg(U: type, x: U) bool {
    return (x >> (#bits(U) - 1)) != 0;
}

pub fn scale_of(U: type, x: U) u32 {
    return #trunc(u32, (x >> (#bits(U) - 8)) & 0x7f);
}

pub fn coef_of(U: type, x: U) U {
    return x & max_coef(U);
}

// 拼成位模式（coef <= max_coef、scale <= 127；0 的符号位是 0）
pub fn make(U: type, neg: bool, scale: u32, coef: U) U {
    const sign: U = if (neg and coef != 0) (1 as U) << (#bits(U) - 1) else 0;
    return sign | ((scale as U) << (#bits(U) - 8)) | coef;
}

// 10^k（X 要装得下；fixed.bsl 也用）。256 位以内的查表；表按无符号的造，有符号的装得下的只会少
pub fn pow10(X: type, k: u32) X {
    if (comptime #bits(X) <= 256) return Powers(#Int(.unsigned, #bits(X))).all[k] as X;
    var p: X = 1;
    for _ in [0..k) { p *= 10; }
    return p;
}

fn Powers(X: type) type {
    return struct {
        const all: [#bits(X) * 1233 / 4096 + 1]X = comptime powers();

        fn powers() [#bits(X) * 1233 / 4096 + 1]X {
            var out: [#bits(X) * 1233 / 4096 + 1]X = undefined;
            var p: X = 1;
            for *x, i in &out, [0..) { if (i != 0) p *= 10; x.* = p; }
            return out;
        }
    };
}

// 十进制的位数（0 是 0）
fn digits(X: type, v: X) u32 {
    if (v == 0) return 0;
    const t = (#bits(X) - #clz(v)) as u32 * 1233 >> 12; // × log10(2)：正好，或者少一位
    return if (v >= pow10(X, t)) t + 1 else t;
}

// num / den（都不是负的），就近、一样近取偶（十进制、定点的舍入共用）
pub fn div_round(X: type, num: X, den: X) X {
    var left: X = undefined;
    const q = div_rem(X, num, den, &left);
    const rest = den - left;
    if (left > rest or (left == rest and (q & 1) == 1)) return q + 1;
    return q;
}

// 商和余数。128 位以上的 LLVM 是一位位移着减的（一次几微秒），这里 64 位一段地除（Knuth 的 D 算法）
fn div_rem(X: type, num: X, den: X, left: *X) X {
    if (comptime #bits(X) <= 128) {
        left.* = num % den;
        return num / den;
    } else {
        const N = comptime (#bits(X) as usize + 63) / 64;
        var u: [N + 1]u64 = undefined;
        var v: [N]u64 = undefined;
        for i in [0..N) {
            u[i] = #trunc(u64, num >> (64 * i) as #TypeOf(#ctz(num)));
            v[i] = #trunc(u64, den >> (64 * i) as #TypeOf(#ctz(num)));
        }
        u[N] = 0;
        var n = N;
        while (n > 1 and v[n - 1] == 0) n -= 1;
        var m = N;
        while (m > 1 and u[m - 1] == 0) m -= 1;
        if (m <= 2 and n <= 2) { // 两边都装得进 128 位
            const x = (u[1] as u128 << 64) | u[0];
            const y = (v[1] as u128 << 64) | v[0];
            left.* = (x % y) as X;
            return (x / y) as X;
        }
        var q: X = 0;
        if (n == 1) {
            var r: u64 = 0;
            var i = m;
            while (i != 0) {
                i -= 1;
                const x = (r as u128 << 64) | u[i];
                q = (q << 64) | (x / v[0]) as X;
                r = (x % v[0]) as u64;
            }
            left.* = r as X;
            return q;
        }
        if (m < n) { left.* = num; return 0; }
        const s = #clz(v[n - 1]) as u32; // 除数顶到最高位，一段商至多估大 2
        if (s != 0) {
            var i = n;
            while (i > 1) { i -= 1; v[i] = (v[i] << s as u6) | (v[i - 1] >> (64 - s) as u6); }
            v[0] <<= s as u6;
            u[m] = u[m - 1] >> (64 - s) as u6;
            i = m;
            while (i > 1) { i -= 1; u[i] = (u[i] << s as u6) | (u[i - 1] >> (64 - s) as u6); }
            u[0] <<= s as u6;
        } else u[m] = 0;
        var j = m - n + 1;
        while (j != 0) {
            j -= 1;
            const top = (u[j + n] as u128 << 64) | u[j + n - 1];
            var guess = top / v[n - 1];
            var over = top % v[n - 1];
            while (guess >> 64 != 0 or guess * v[n - 2] > (over << 64 | u[j + n - 2])) {
                guess -= 1;
                over += v[n - 1];
                if (over >> 64 != 0) break;
            }
            var borrow: u128 = 0;
            for i in [0..n) {
                const p = guess * v[i] + borrow;
                const low = #trunc(u64, p);
                borrow = (p >> 64) + (if (u[i + j] < low) 1 else 0);
                u[i + j] -%= low;
            }
            const short = u[j + n] as u128 < borrow;
            u[j + n] -%= #trunc(u64, borrow);
            if (short) { // 还是估大了一：补回去
                guess -= 1;
                var carry: u64 = 0;
                for i in [0..n) {
                    const x = u[i + j] as u128 + v[i] + carry;
                    u[i + j] = #trunc(u64, x);
                    carry = (x >> 64) as u64;
                }
                u[j + n] +%= carry;
            }
            q = (q << 64) | guess as X;
        }
        var r: X = 0;
        var i = n;
        while (i != 0) {
            i -= 1;
            r = (r << 64) | (if (s == 0) u[i] else (u[i] >> s as u6) | (u[i + 1] << (64 - s) as u6)) as X;
        }
        left.* = r;
        return q;
    }
}

// 精确的值 mag × 10^-scale 放进 U：小数位数超过 127、系数装不下时从末尾去掉最少的几位（从精确的值只舍入一次）；
// 整数部分都装不下时是 null（溢出）。X 要比 mag 多出几位（10^(位数 + 1) 装得下）
fn fit(U: type, X: type, neg: bool, scale: u32, mag: X) ?U {
    const c = max_coef(U) as X;
    if (mag <= c and scale <= max_scale) return make(U, neg, scale, mag as U);
    const dm = digits(X, mag);
    // 按位数估：至少去掉 dm - dc 位，小数位数也至多 127；估少了一位（或者舍入进了一位）再多去一位
    var drop: u32 = #max(
        if (scale > max_scale) scale - max_scale else 0, if (dm > digits(X, c)) dm - digits(X, c) else 0
    );
    while (true) {
        if (drop > scale) return null;
        if (drop > dm) return 0; // 去掉的比整个数还长：舍成 0（小数位数也是 0）
        const q = div_round(X, mag, pow10(X, drop));
        if (q <= c) return make(U, neg, scale - drop, q as U);
        drop += 1;
    }
}

fn overflow() noreturn {
    #panic("decimal overflow");
}

// ---------------------------------------------------------------- 加减乘除

// 两个数按同一个小数位数对齐（X 要装得下系数 × 10^127）
fn aligned(U: type, X: type, x: U, s: u32) X {
    return (coef_of(U, x) as X) * pow10(X, s - scale_of(U, x));
}

pub fn checked_add_bits(U: type, a: U, b: U) ?U {
    const sa = scale_of(U, a);
    const sb = scale_of(U, b);
    const s = #max(sa, sb);
    const na = is_neg(U, a);
    const nb = is_neg(U, b);
    // 小数位数差得不多：两倍宽的整数就够；差得多时用装得下系数 × 10^127 的
    if (s - #min(sa, sb) <= 18) return add_in(U, #Int(.unsigned, 2 * #bits(U)), a, b, s, na, nb);
    return add_in(U, #Int(.unsigned, #bits(U) + 440), a, b, s, na, nb);
}

fn add_in(U: type, X: type, a: U, b: U, s: u32, na: bool, nb: bool) ?U {
    const x = aligned(U, X, a, s);
    const y = aligned(U, X, b, s);
    if (na == nb) return fit(U, X, na, s, x + y);
    if (x >= y) return fit(U, X, na, s, x - y);
    return fit(U, X, nb, s, y - x);
}

pub fn add_bits(U: type, a: U, b: U) U {
    return checked_add_bits(U, a, b) ?? overflow();
}

pub fn negate_bits(U: type, x: U) U {
    if (coef_of(U, x) == 0) return x;
    return x ^ ((1 as U) << (#bits(U) - 1));
}

pub fn checked_sub_bits(U: type, a: U, b: U) ?U {
    return checked_add_bits(U, a, negate_bits(U, b));
}

pub fn sub_bits(U: type, a: U, b: U) U {
    return checked_sub_bits(U, a, b) ?? overflow();
}

pub fn checked_mul_bits(U: type, a: U, b: U) ?U {
    const X = #Int(.unsigned, 2 * #bits(U));
    const p = (coef_of(U, a) as X) * (coef_of(U, b) as X);
    return fit(U, X, is_neg(U, a) != is_neg(U, b), scale_of(U, a) + scale_of(U, b), p);
}

pub fn mul_bits(U: type, a: U, b: U) U {
    return checked_mul_bits(U, a, b) ?? overflow();
}

// 除以 0 是 panic（checked_div 也是：它只管溢出）
pub fn checked_div_bits(U: type, a: U, b: U) ?U {
    const X = #Int(.unsigned, 2 * #bits(U)); // 被除数至多是两个系数的位数加 1
    const ca = coef_of(U, a) as X;
    const cb = coef_of(U, b) as X;
    if (cb == 0) #panic("decimal division by zero");
    if (ca == 0) return 0;
    const neg = is_neg(U, a) != is_neg(U, b);
    const sa = scale_of(U, a) as i32;
    const sb = scale_of(U, b) as i32;
    const c = max_coef(U) as X;
    // 商 q = ca × 10^e / cb，结果的小数位数 s = e + sa - sb（0 … 127）：e 取放得下的最大的那个
    const e_min: i32 = #max(0, sb - sa);
    const e_max: i32 = max_scale as i32 + sb - sa;
    if (e_max < e_min) return null;
    const cap = digits(X, c) as i32; // 系数至多这么多位
    const da = digits(X, ca) as i32;
    const db = digits(X, cb) as i32;
    var e = #min(e_max, cap - da + db + 1);
    if (e < e_min) {
        e = e_min;
        if (da + e > cap + db + 1) return null; // 商比系数还长：放不下
    }
    while (true) {
        const num = ca * pow10(X, e as u32);
        var left: X = undefined;
        var q = div_rem(X, num, cb, &left);
        const rest = cb - left;
        if (left > rest or (left == rest and (q & 1) == 1)) q += 1;
        if (q <= c) {
            var s = (e + sa - sb) as u32;
            var v = q as U;
            if (left == 0) { // 精确：去掉末尾的 0，取最短的写法
                for k in [_]u32{ 16, 8, 4, 2, 1 } {
                    const p = pow10(U, k);
                    while (s >= k and v % p == 0) {
                        v /= p;
                        s -= k;
                    }
                }
            }
            return make(U, neg, s, v);
        }
        if (e == e_min) return null; // 整数部分都放不下
        e -= 1;
    }
}

pub fn div_bits(U: type, a: U, b: U) U {
    return checked_div_bits(U, a, b) ?? overflow();
}

// a - trunc(a / b) × b（精确，余数和被除数同号）；除以 0 是 panic
pub fn rem_bits(U: type, a: U, b: U) U {
    const X = #Int(.unsigned, #bits(U) + 440);
    if (coef_of(U, b) == 0) #panic("decimal division by zero");
    const s = #max(scale_of(U, a), scale_of(U, b));
    const x = aligned(U, X, a, s);
    const y = aligned(U, X, b, s);
    return fit(U, X, is_neg(U, a), s, x % y) ?? overflow(); // 余数比两边都小，不会溢出
}

// -1 / 0 / 1（按值：2.50 == 2.5）
pub fn cmp_bits(U: type, a: U, b: U) i32 {
    const na = is_neg(U, a) and coef_of(U, a) != 0;
    const nb = is_neg(U, b) and coef_of(U, b) != 0;
    if (na != nb) return if (na) -1 else 1;
    const sa = scale_of(U, a);
    const sb = scale_of(U, b);
    const gap = #max(sa, sb) - #min(sa, sb);
    // 小数位数一样：系数直接比；差得不多：两倍宽的整数就够；差得多时用装得下系数 × 10^127 的
    const c = if (gap == 0) order(U, coef_of(U, a), coef_of(U, b))
        else if (gap <= 18) cmp_in(U, #Int(.unsigned, 2 * #bits(U)), a, b)
        else cmp_in(U, #Int(.unsigned, #bits(U) + 440), a, b);
    return if (na) -c else c;
}

fn cmp_in(U: type, X: type, a: U, b: U) i32 {
    const s = #max(scale_of(U, a), scale_of(U, b));
    return order(X, aligned(U, X, a, s), aligned(U, X, b, s));
}

fn order(X: type, x: X, y: X) i32 {
    return if (x < y) -1 else if (x > y) 1 else 0;
}

// 去掉末尾的 0（同一个值只有一种写法：哈希、当键用）
pub fn normalize_bits(U: type, x: U) U {
    var c = coef_of(U, x);
    var s = scale_of(U, x);
    while (s > 0 and c % 10 == 0) {
        c /= 10;
        s -= 1;
    }
    if (c == 0) s = 0;
    return make(U, is_neg(U, x), s, c);
}

// ---------------------------------------------------------------- 转换

// 整数（任何整数类型）：小数位数是 0；装不下是 null
pub fn checked_from_int_bits(U: type, v: $I) ?U {
    const X = #Int(.unsigned, #bits(I) + #bits(U));
    const w = v as #Int(.signed, #bits(I) + 1); // 多一位：最小的负数取反也装得下
    const neg = w < 0;
    const mag: X = if (neg) (-w) as X else w as X;
    if (mag > max_coef(U) as X) return null;
    return make(U, neg, 0, mag as U);
}

pub fn from_int_bits(U: type, v: $I) U {
    return checked_from_int_bits(U, v) ?? overflow();
}

// 向 0 截断成整数类型 I；装不下是 null
pub fn checked_to_int_bits(U: type, I: type, x: U) ?I {
    const X = #Int(.unsigned, #bits(I) + #bits(U));
    const W = #Int(.unsigned, #bits(U) + 440); // 10^127 装得下
    const t = ((coef_of(U, x) as W) / pow10(W, scale_of(U, x))) as X;
    const neg = is_neg(U, x) and t != 0;
    if (neg) {
        if (!#is_signed(I)) return null;
        const lim = (1 as X) << (#bits(I) - 1); // 最小的负数的大小
        if (t > lim) return null;
        return ((0 as X) -% t) as I;
    }
    const room: X = if (#is_signed(I)) ((1 as X) << (#bits(I) - 1)) - 1 else ((1 as X) << #bits(I)) - 1;
    if (t > room) return null;
    return t as I;
}

pub fn to_int_bits(U: type, I: type, x: U) I {
    return checked_to_int_bits(U, I, x) ?? overflow();
}

// 换宽度：变宽是精确的，变窄时同 fit（装不下是 null）
pub fn checked_resize_bits(U: type, V: type, x: U) ?V {
    const X = #Int(.unsigned, #bits(U) + #bits(V));
    return fit(V, X, is_neg(U, x), scale_of(U, x), coef_of(U, x) as X);
}

pub fn resize_bits(U: type, V: type, x: U) V {
    return checked_resize_bits(U, V, x) ?? overflow();
}

// f64 → 十进制：取 f64 读回来一样的最短十进制写法（同 Java 的 BigDecimal.valueOf、打印 f64 用的那个，fmt/ryu.bsl：0.1 是 0.1，
// 不是它精确的二进制值 0.1000000000000000055…），放不下时再舍入（同 fit）；NaN、无穷、装不下是 null（自己定的）
pub fn checked_from_f64_bits(U: type, v: f64) ?U {
    const X = #Int(.unsigned, #bits(U) + 440);
    if (v != v or v - v != 0) return null;
    if (v == 0) return 0;
    const neg = v < 0;
    const d = ryu.shortest_f64(if (neg) -v else v);
    if (d.exp >= 0) {
        if (digits(u64, d.digits) + (d.exp as u32) > digits(X, max_coef(U) as X)) return null; // 整数部分都放不下
        return fit(U, X, neg, 0, (d.digits as X) * pow10(X, d.exp as u32));
    }
    return fit(U, X, neg, (-d.exp) as u32, d.digits as X);
}

pub fn from_f64_bits(U: type, v: f64) U {
    return checked_from_f64_bits(U, v) ?? overflow();
}

// 最接近的 f64：系数 / 10^s，用够宽的整数算出 64 位以上的商再舍入
pub fn to_f64_bits(U: type, x: U) f64 {
    const X = #Int(.unsigned, #bits(U) + 640);
    const c = coef_of(U, x);
    if (c == 0) return 0;
    const s = scale_of(U, x);
    // q = c × 2^sh / 10^s，sh 让 q 有 64 位以上；值 = q × 2^-sh
    const den = pow10(X, s);
    const sh: u32 = 64 + (s * 4); // 10^s < 2^(4s)
    const num = (c as X) << (sh as #Int(.unsigned, 16));
    var q = num / den;
    if (num % den != 0) q |= 1; // 粘住的位：q 至少 64 位，比 f64 的 53 位多，最低位不改舍入
    // q 取最高 64 位（再粘住）转成 f64，乘回 2 的幂
    var n: u32 = 0;
    var t = q;
    while (t != 0) {
        t >>= 1;
        n += 1;
    }
    var top: u64 = 0;
    var extra: i32 = 0;
    if (n > 64) {
        const cut = n - 64;
        top = #trunc(u64, q >> (cut as #Int(.unsigned, 16)));
        if ((q & (((1 as X) << (cut as #Int(.unsigned, 16))) - 1)) != 0) top |= 1;
        extra = cut as i32;
    } else {
        top = #trunc(u64, q);
    }
    var v = top as f64;
    var e = extra - (sh as i32);
    while (e < -1000) {
        v *= 0x1p-1000;
        e += 1000;
    }
    while (e > 1000) {
        v *= 0x1p1000;
        e -= 1000;
    }
    v *= #bit_cast(f64, ((e + 1023) as u64) << 52);
    return if (is_neg(U, x)) -v else v;
}

// ---------------------------------------------------------------- 写、读

// {d}：带上自己的小数位数（2.50）；{d:.N}：N 位小数（多的就近、一样近取偶，少的在末尾补 0）；宽度、对齐、补 0、+ 同数
pub fn write_bits(U: type, w: io.Writer, x: U, spec: fmt.Spec) !void {
    var c = coef_of(U, x);
    var s = scale_of(U, x);
    var pad: u32 = 0;
    if (spec.has_precision) {
        const want = #min(spec.precision, 200);
        if (want < s) {
            const X = #Int(.unsigned, #bits(U) + 440);
            c = div_round(X, c as X, pow10(X, s - want)) as U; // 变小了，装得下
            s = want;
        } else {
            pad = want - s;
        }
    }
    const sign = if (is_neg(U, x) and c != 0) "-" else if (spec.plus) "+" else "";
    var buf: [520]u8 = undefined; // 至多 152 位数字、小数点、补的 200 个 0、前面的 0
    var at: usize = buf.len;
    for _ in [0..pad) {
        at -= 1;
        buf[at] = '0';
    }
    if (pad > 0 and s == 0) {
        at -= 1;
        buf[at] = '.';
    }
    var n: u32 = 0;
    while (c != 0 or n <= s) { // 至少写到个位
        if (n == s and s > 0) {
            at -= 1;
            buf[at] = '.';
        }
        at -= 1;
        buf[at] = '0' + #trunc(u8, c % 10);
        c /= 10;
        n += 1;
    }
    return fmt.write_numeric(w, sign, buf[at..], spec);
}

// "12.50"、"-3"、"1e-3"、"1_000.5"：精确的值舍入一次放进 U（同 fit）；写错的、装不下的是 null
pub fn parse_bits(U: type, text: []const u8) ?U {
    const X = #Int(.unsigned, #bits(U) + 440);
    var s = text;
    var neg = false;
    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    // 只留比系数多 3 位的有效数字（够舍入用）；再往后的只看是不是 0，不是 0 时补一位 1（粘住的位：比截掉的大一点、又不到下一个）
    const keep = digits(U, max_coef(U)) + 3;
    var mag: X = 0;
    var kept: u32 = 0;
    var frac: i32 = 0;
    var point = false;
    var any = false;
    var i: usize = 0;
    var sticky = false;
    var extra: i32 = 0; // 小数点前丢掉的位数
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (ch == '_') continue;
        if (ch == '.') {
            if (point) return null;
            point = true;
            continue;
        }
        if (ch == 'e' or ch == 'E') break;
        if (ch < '0' or ch > '9') return null;
        any = true;
        if (kept < keep) {
            mag = mag * 10 + (ch - '0');
            if (mag != 0) kept += 1;
            if (point) frac += 1;
        } else {
            if (ch != '0') sticky = true;
            if (!point) extra += 1;
        }
    }
    if (!any) return null;
    if (sticky) {
        mag = mag * 10 + 1;
        frac += 1;
    }
    var exp: i32 = 0;
    if (i < s.len) {
        const e = fmt.parse_exponent(s[i + 1 ..], true) ?? return null;
        if (e > 1000 or e < -1000) return null;
        exp = e as i32;
    }
    var scale = frac - exp - extra;
    if (scale < 0) { // 整数部分有 10^-scale：乘上去（太大的放不下）
        if (mag == 0) return 0;
        if (digits(X, mag) + ((-scale) as u32) > keep) return null;
        mag *= pow10(X, (-scale) as u32);
        scale = 0;
    }
    if (scale > 2000) return 0; // 小到舍成 0
    return fit(U, X, neg, scale as u32, mag);
}

// ---------------------------------------------------------------- 按类型的：检查器把 d64 这些的运算、转换、插值换成调这些（T 是 d64 … d512）

pub fn add(a: $T, b: T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, add_bits(U, #bit_cast(U, a), #bit_cast(U, b)));
}

pub fn sub(a: $T, b: T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, sub_bits(U, #bit_cast(U, a), #bit_cast(U, b)));
}

pub fn mul(a: $T, b: T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, mul_bits(U, #bit_cast(U, a), #bit_cast(U, b)));
}

pub fn div(a: $T, b: T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, div_bits(U, #bit_cast(U, a), #bit_cast(U, b)));
}

pub fn rem(a: $T, b: T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, rem_bits(U, #bit_cast(U, a), #bit_cast(U, b)));
}

pub fn checked_add(a: $T, b: T) ?T {
    const U = #Int(.unsigned, #bits(T));
    const r = checked_add_bits(U, #bit_cast(U, a), #bit_cast(U, b)) ?? return null;
    return #bit_cast(T, r);
}

pub fn checked_sub(a: $T, b: T) ?T {
    const U = #Int(.unsigned, #bits(T));
    const r = checked_sub_bits(U, #bit_cast(U, a), #bit_cast(U, b)) ?? return null;
    return #bit_cast(T, r);
}

pub fn checked_mul(a: $T, b: T) ?T {
    const U = #Int(.unsigned, #bits(T));
    const r = checked_mul_bits(U, #bit_cast(U, a), #bit_cast(U, b)) ?? return null;
    return #bit_cast(T, r);
}

pub fn checked_div(a: $T, b: T) ?T {
    const U = #Int(.unsigned, #bits(T));
    const r = checked_div_bits(U, #bit_cast(U, a), #bit_cast(U, b)) ?? return null;
    return #bit_cast(T, r);
}

pub fn negate(x: $T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, negate_bits(U, #bit_cast(U, x)));
}

pub fn abs(x: $T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, #bit_cast(U, x) & ~((1 as U) << (#bits(T) - 1)));
}

// -1 / 0 / 1（按值）
pub fn cmp(a: $T, b: T) i32 {
    const U = #Int(.unsigned, #bits(T));
    return cmp_bits(U, #bit_cast(U, a), #bit_cast(U, b));
}

pub fn min(a: $T, b: T) T {
    return if (cmp(a, b) <= 0) a else b;
}

pub fn max(a: $T, b: T) T {
    return if (cmp(a, b) >= 0) a else b;
}

pub fn is_decimal(T: type) bool {
    return T == d64 or T == d128 or T == d256 or T == d512;
}

// 四舍五入到小数点后 digits 位（负的往左数），正好一半的远离 0
pub fn round_to(x: $T, places: i32) T {
    const U = #Int(.unsigned, #bits(T));
    const X = #Int(.unsigned, 2 * #bits(U));
    const u = #bit_cast(U, x);
    const scale = scale_of(U, u) as i32;
    if (places >= scale) return x;
    const drop = (scale - places) as u32;
    const coef = coef_of(U, u);
    if (drop > digits(U, coef)) return 0; // 比一半小
    const p = pow10(X, drop);
    const q = (coef as X + p / 2) / p;
    const mag = if (places >= 0) q else q * pow10(X, #abs(places) as u32); // 往左数：补回 0
    return #bit_cast(T, fit(U, X, is_neg(U, u), #max(places, 0) as u32, mag) ?? overflow());
}

pub fn normalize(x: $T) T {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, normalize_bits(U, #bit_cast(U, x)));
}

pub fn from_int(T: type, v: $I) T {
    return #bit_cast(T, from_int_bits(#Int(.unsigned, #bits(T)), v));
}

pub fn checked_from_int(T: type, v: $I) ?T {
    const r = checked_from_int_bits(#Int(.unsigned, #bits(T)), v) ?? return null;
    return #bit_cast(T, r);
}

pub fn to_int(I: type, x: $T) I {
    const U = #Int(.unsigned, #bits(T));
    return to_int_bits(U, I, #bit_cast(U, x));
}

pub fn checked_to_int(I: type, x: $T) ?I {
    const U = #Int(.unsigned, #bits(T));
    return checked_to_int_bits(U, I, #bit_cast(U, x));
}

pub fn resize(V: type, x: $T) V {
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(V, resize_bits(U, #Int(.unsigned, #bits(V)), #bit_cast(U, x)));
}

pub fn checked_resize(V: type, x: $T) ?V {
    const U = #Int(.unsigned, #bits(T));
    const r = checked_resize_bits(U, #Int(.unsigned, #bits(V)), #bit_cast(U, x)) ?? return null;
    return #bit_cast(V, r);
}

pub fn from_f64(T: type, v: f64) T {
    return #bit_cast(T, from_f64_bits(#Int(.unsigned, #bits(T)), v));
}

pub fn checked_from_f64(T: type, v: f64) ?T {
    const r = checked_from_f64_bits(#Int(.unsigned, #bits(T)), v) ?? return null;
    return #bit_cast(T, r);
}

pub fn to_f64(x: $T) f64 {
    const U = #Int(.unsigned, #bits(T));
    return to_f64_bits(U, #bit_cast(U, x));
}

// 插值 {d} 调它（同 fmt.write_* 的参数次序）
pub fn write(w: io.Writer, x: $T, spec: fmt.Spec) !void {
    const U = #Int(.unsigned, #bits(T));
    return write_bits(U, w, #bit_cast(U, x), spec);
}

pub fn parse(T: type, text: []const u8) ?T {
    const r = parse_bits(#Int(.unsigned, #bits(T)), text) ?? return null;
    return #bit_cast(T, r);
}

// ---------------------------------------------------------------- 测试（随机的和 Python 按同样的规矩用分数算的对过，四种宽度 1300 组；这里是边上的，拿 uN 直接用 *_bits）

fn same(U: type, x: U, spec: fmt.Spec, want: []const u8) bool {
    var buf: [600]u8 = undefined;
    var w = io.FixedWriter.init(&buf);
    write_bits(U, w.writer(), x, spec) catch return false;
    return w.written() == want;
}

fn dec(text0: []const u8) u64 {
    return parse_bits(u64, text0).!;
}

test "十进制：四则、小数位数、舍入、溢出" {
    try #expect(same(u64, add_bits(u64, dec("12.50"), dec("0.25")), .{}, "12.75"));
    try #expect(same(u64, mul_bits(u64, dec("1.5"), dec("1.5")), .{}, "2.25"));
    try #expect(same(u64, div_bits(u64, dec("6.00"), dec("3")), .{}, "2")
        and same(u64, div_bits(u64, dec("1"), dec("4")), .{}, "0.25"));
    try #expect(same(u64, div_bits(u64, dec("1"), dec("3")), .{}, "0.33333333333333333")); // 有效数字占满：17 位（3 开头的 17 位数小于 2^56）
    try #expect(same(u64, div_bits(u64, dec("2"), dec("3")), .{}, "0.66666666666666667"));
    try #expect(same(u64, rem_bits(u64, dec("-7.5"), dec("2")), .{}, "-1.5"));
    try #expect(cmp_bits(u64, dec("2.50"), dec("2.5")) == 0 and cmp_bits(u64, dec("-0.1"), dec("0")) < 0);
    try #expect(checked_mul_bits(u64, dec("10000000000"), dec("10000000000")) == null); // 1e20：16 位有效数字放不下
    try #expect(same(u64, add_bits(u64, dec("1"), dec("1e-100")), .{}, "1.0000000000000000")); // 后面那个舍掉了，小数位数照大的那边去掉最少的
}

test "十进制的除法：小数位数差得很远、128 位以上的一段段地除" {
    const tiny = make(u64, false, 100, 1); // 1e-100
    try #expect(checked_div_bits(u64, dec("12345678901234567"), tiny) == null
        and checked_div_bits(u64, dec("1"), tiny) == null);
    try #expect(same(u64, div_bits(u64, make(u64, false, 90, 3), tiny), .{}, "30000000000"));
    const big = parse_bits(u128, "340282366920938463463374607431768.211").!;
    try #expect(div_bits(u128, big, big) == parse_bits(u128, "1").!);
    try #expect(div_bits(u128, parse_bits(u128, "1").!, parse_bits(u128, "7").!)
        == parse_bits(u128, "0.142857142857142857142857142857142857").!);
    for bits in [_]u8{ 0, 1, 63, 64, 65, 127, 128, 200 } { // 段的边上：商 × 除数 + 余数是原数
        const den: u256 = ((1 as u256) << bits) +% (if (bits > 60) ((1 as u256) << (bits - 60)) - 1 else 0);
        for x in [_]u256{ 0, 1, ~(0 as u256), ~(0 as u256) << 128, (1 as u256) << 255, den, den -% 1, den *% 12345 } {
            var left: u256 = undefined;
            const q = div_rem(u256, x, den, &left);
            try #expect(left < den and q *% den +% left == x);
        }
    }
}

test "十进制：转换和写法" {
    try #expect(same(u64, from_f64_bits(u64, 0.1), .{}, "0.1") and same(u64, from_f64_bits(u64, 1e-130), .{}, "0"));
    try #expect(to_f64_bits(u64, dec("0.1")) == 0.1 and to_int_bits(u64, i64, dec("-12.9")) == -12);
    try #expect(checked_from_f64_bits(u64, 1e17) == null and checked_to_int_bits(u64, u8, dec("256")) == null);
    try #expect(same(u64, dec("2.5"), .{ .precision = 0, .has_precision = true }, "2")
        and same(u64, dec("3.5"), .{ .precision = 0, .has_precision = true }, "4"));
    try #expect(same(u64, dec("1.5"), .{ .precision = 3, .has_precision = true }, "1.500")
        and same(u64, dec("-0.004"), .{ .precision = 2, .has_precision = true }, "0.00"));
    try #expect(same(u64, dec("12.5"), .{ .width = 8, .zero = true }, "000012.5")
        and same(u64, dec("7"), .{ .plus = true }, "+7"));
    try #expect(parse_bits(u64, "1.2.3") == null
        and parse_bits(u64, "1e") == null
        and parse_bits(u64, "99999999999999999999") == null);
    try #expect(same(u128, resize_bits(u64, u128, dec("-3.25")), .{}, "-3.25"));
}
