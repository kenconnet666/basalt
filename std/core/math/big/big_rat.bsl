//*
任意精度的有理数 RatBig（docs/plan.md 第十五批的数的类型 ⑤；编译器的检查器拿它算没定类型的小数常量，第 ② 项）：
分子、分母是同一块 arena 上的 IntBig，总是约到最简、分母是正的；同 IntBig，值不改、结果在 arena 里。

    const r = math.RatBig.parse(&arena, "0.1").!;          // 精确的 1/10（不是最近的 f64）
    const s = r * 3 - math.RatBig.parse(&arena, "3/10").!;
    io.println($"{s} {s.to_f64()} {r:.30}");              // 0  0  0.100000000000000000000000000000

变成二进制浮点（to_float_bits，任何一种格式：f16 … f128）只舍入一次（就近、一样近取偶；太大的是无穷、太小的是次正规数或 0），
所以 0.1 落到 f16 / f80 / f128 上都是各自最近的那个（自己定的做法：分子、分母按 2 的幂对齐以后整除，余数决定进位）。
写出来（format）：{r:.6e} 是科学计数（没写精度是 15 位），比 f64 大、比它小的也对；{r} 分母是 1 时是整数，只含因子 2 和 5（有限小数）时是精确的小数，别的写成 分子/分母；{r:.N} 是 N 位小数（就近、一样近取偶）。
*//

import std.core.mem;
import std.core.io;
import std.core.fmt;
import .big_int.{IntBig};
pub import std.core.fmt.float_wide.{Format, f16_format, bf16_format, f32_format, f64_format, f80_format, f128_format}; // 浮点的格式（同 fmt 写浮点用的）

pub const RatBig = struct {
    num: IntBig, // 带符号
    den: IntBig, // 正的，和 num 互质
    minus: bool = false, // 是 0，而且是 0 取负来的：变成浮点时是 -0.0（编译器拿它算 const z = -0.0;）。算、比较时和 0 一样

    // ------------------------------------------------------------ 造

    // 整数（任何整数类型），或者浮点（f16 … f128 的精确值；NaN、无穷不收，给 null）
    pub fn init(arena: *mem.Arena, v: $T) ?RatBig {
        if (#type_kind(T) == .float) return from_float_bits(arena, float_bits(v), float_format(T));
        return .{ .num = IntBig.init(arena, v), .den = IntBig.init(arena, 1 as i64) };
    }

    // num / den（约分；den 是 0 是 panic）
    pub fn from_ints(num: IntBig, den: IntBig) RatBig {
        if (den.is_zero()) #panic("RatBig: zero denominator");
        const g = IntBig.gcd(num, den);
        var n = num;
        var d = den;
        if (!(g == 1)) {
            n = num.divmod(g).q;
            d = den.divmod(g).q;
        }
        if (d.neg) {
            n = n.negate();
            d = d.negate();
        }
        return .{ .num = n, .den = d };
    }

    // 二进制浮点的位模式的精确值（格式见 Format）；NaN、无穷给 null
    pub fn from_float_bits(arena: *mem.Arena, bits: u128, f: Format) ?RatBig {
        const mb = f.mantissa_bits;
        const emask = ((1 as u32) << (f.exponent_bits as u5)) - 1;
        const ef = #trunc(u32, (bits >> (mb as u7)) & emask);
        var m = bits & (((1 as u128) << (mb as u7)) - 1);
        if (ef == emask) return null;
        const bias: i64 = (1 << ((f.exponent_bits - 1) as u6)) - 1;
        var e: i64 = 0;
        if (f.explicit_leading_bit) {
            e = ((if (ef == 0) 1 else ef) as i64) - bias - ((mb as i64) - 1);
        } else if (ef == 0) {
            e = 1 - bias - (mb as i64);
        } else {
            m |= (1 as u128) << (mb as u7);
            e = (ef as i64) - bias - (mb as i64);
        }
        const neg = ((bits >> ((mb + f.exponent_bits) as u7)) & 1) == 1;
        const n = IntBig.init(arena, m);
        const signed_n = if (neg) n.negate() else n;
        const one = IntBig.init(arena, 1 as i64);
        if (e >= 0) return .{ .num = signed_n.shl(e as u64), .den = one };
        return RatBig.from_ints(signed_n, one.shl((-e) as u64));
    }

    // 小数（1.5、1e-3、.5、1_000.25，可带 + / -）、十六进制浮点（0x1.8p3）、整数（十进制或 0x / 0o / 0b）、分数（3/4）；
    // 写错的给 null。指数大得离谱（|指数| 超过 100000）的也给 null（自己定的：10^100000 已经有 4 万多字节）
    pub fn parse(arena: *mem.Arena, text: []const u8) ?RatBig {
        if (text.index_of("/")) |slash| {
            const n = IntBig.parse(arena, text[0..slash]) ?? return null;
            const d = IntBig.parse(arena, text[slash + 1 ..]) ?? return null;
            if (d.is_zero()) return null;
            return RatBig.from_ints(n, d);
        }
        var s = text;
        var neg = false;
        if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
            neg = s[0] == '-';
            s = s[1..];
        }
        const hex = s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X');
        if (!hex and s.len > 2 and s[0] == '0' and (s[1] == 'o' or s[1] == 'O' or s[1] == 'b' or s[1] == 'B')) {
            const n = IntBig.parse(arena, s) ?? return null;
            return .{ .num = if (neg) n.negate() else n, .den = IntBig.init(arena, 1 as i64) };
        }
        if (hex) s = s[2..];
        const base: u64 = if (hex) 16 else 10;
        // 尾数的数字（去掉小数点和 _）、小数点后有几位、指数
        var digits: [64]u8 = undefined; // 一段一段收进 IntBig（每段至多 15 位）
        var mant = IntBig.zero(arena);
        var chunk_len: usize = 0;
        var frac: i64 = 0;
        var seen_point = false;
        var any = false;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const ch = s[i];
            if (ch == '_') continue;
            if (ch == '.') {
                if (seen_point) return null;
                seen_point = true;
                continue;
            }
            const is_exp = if (hex) (ch == 'p' or ch == 'P') else (ch == 'e' or ch == 'E');
            if (is_exp) break;
            const d: u64 = if (ch >= '0' and ch <= '9') ch - '0'
                else if (hex and ch >= 'a' and ch <= 'f') ch - 'a' + 10
                else if (hex and ch >= 'A' and ch <= 'F') ch - 'A' + 10
                else 99;
            if (d >= base) return null;
            digits[chunk_len] = ch;
            chunk_len += 1;
            any = true;
            if (seen_point) frac += 1;
            if (chunk_len == 15) {
                mant = push_digits(arena, mant, digits[0..chunk_len], base);
                chunk_len = 0;
            }
        }
        if (!any) return null;
        if (chunk_len > 0) mant = push_digits(arena, mant, digits[0..chunk_len], base);
        var exp: i64 = 0;
        if (i < s.len) { // 指数
            exp = fmt.parse_exponent(s[i + 1 ..], true) ?? return null;
            if (exp > 100_000 or exp < -100_000) return null;
        } else if (hex and seen_point) {
            return null; // 十六进制浮点要有 p 指数（同 C）
        }
        // 值 = mant × base^(-frac) × (10 或 2)^exp
        if (neg) mant = mant.negate();
        const one = IntBig.init(arena, 1 as i64);
        if (hex) {
            const e2 = exp - 4 * frac;
            if (e2 >= 0) return .{ .num = mant.shl(e2 as u64), .den = one };
            return RatBig.from_ints(mant, one.shl((-e2) as u64));
        }
        const e10 = exp - frac;
        if (e10 > 100_000 or e10 < -100_000) return null;
        const ten = IntBig.init(arena, 10 as i64);
        if (e10 >= 0) return .{ .num = mant * ten ** (e10 as u64), .den = one };
        return RatBig.from_ints(mant, ten ** ((-e10) as u64));
    }

    // ------------------------------------------------------------ 看

    pub fn is_zero(self: RatBig) bool {
        return self.num.is_zero();
    }

    pub fn sign(self: RatBig) i32 {
        return self.num.sign();
    }

    pub fn is_int(self: RatBig) bool {
        return self.den == 1;
    }

    // 向 0 截断成整数
    pub fn trunc(self: RatBig) IntBig {
        return self.num.divmod(self.den).q;
    }

    // 向下取整
    pub fn floor(self: RatBig) IntBig {
        return self.num.div_floor(self.den);
    }

    // ------------------------------------------------------------ 算

    pub fn negate(self: RatBig) RatBig {
        return .{ .num = self.num.negate(), .den = self.den, .minus = self.is_zero() and !self.minus };
    }

    pub fn abs(self: RatBig) RatBig {
        return .{ .num = self.num.abs(), .den = self.den };
    }

    pub fn add(a: RatBig, b: RatBig) RatBig {
        if (a.den == b.den) return RatBig.from_ints(a.num + b.num, a.den);
        return RatBig.from_ints(a.num * b.den + b.num * a.den, a.den * b.den);
    }

    pub fn sub(a: RatBig, b: RatBig) RatBig {
        return a + (-b);
    }

    pub fn mul(a: RatBig, b: RatBig) RatBig {
        return RatBig.from_ints(a.num * b.num, a.den * b.den);
    }

    // 除以 0 是 panic
    pub fn div(a: RatBig, b: RatBig) RatBig {
        if (b.is_zero()) #panic("RatBig: division by zero");
        return RatBig.from_ints(a.num * b.den, a.den * b.num);
    }

    pub fn cmp(a: RatBig, b: RatBig) i32 {
        return (a.num * b.den).cmp(b.num * a.den);
    }

    fn of(self: RatBig, v: i64) RatBig {
        return .{ .num = IntBig.init(self.num.arena, v), .den = IntBig.init(self.num.arena, 1 as i64) };
    }

    // ------------------------------------------------------------ 运算符（和 i64 混着写：两边都有）

    pub fn operator+(a: RatBig, b: RatBig) RatBig { return a.add(b); }
    pub fn operator+(a: RatBig, b: i64) RatBig { return a.add(a.of(b)); }
    pub fn operator+(a: i64, b: RatBig) RatBig { return b.of(a).add(b); }
    pub fn operator-(a: RatBig, b: RatBig) RatBig { return a.sub(b); }
    pub fn operator-(a: RatBig, b: i64) RatBig { return a.sub(a.of(b)); }
    pub fn operator-(a: i64, b: RatBig) RatBig { return b.of(a).sub(b); }
    pub fn operator-(a: RatBig) RatBig { return a.negate(); }
    pub fn operator*(a: RatBig, b: RatBig) RatBig { return a.mul(b); }
    pub fn operator*(a: RatBig, b: i64) RatBig { return a.mul(a.of(b)); }
    pub fn operator*(a: i64, b: RatBig) RatBig { return b.of(a).mul(b); }
    pub fn operator/(a: RatBig, b: RatBig) RatBig { return a.div(b); }
    pub fn operator/(a: RatBig, b: i64) RatBig { return a.div(a.of(b)); }
    pub fn operator/(a: i64, b: RatBig) RatBig { return b.of(a).div(b); }
    pub fn operator==(a: RatBig, b: RatBig) bool { return a.cmp(b) == 0; }
    pub fn operator==(a: RatBig, b: i64) bool { return a.cmp(a.of(b)) == 0; }
    pub fn operator<(a: RatBig, b: RatBig) bool { return a.cmp(b) < 0; }
    pub fn operator<(a: RatBig, b: i64) bool { return a.cmp(a.of(b)) < 0; }
    pub fn operator<(a: i64, b: RatBig) bool { return b.of(a).cmp(b) < 0; }

    // ------------------------------------------------------------ 变成二进制浮点

    // 舍入一次到格式 f（就近、一样近取偶）：给位模式；太大的是无穷
    pub fn to_float_bits(self: RatBig, f: Format) u128 {
        const mb = f.mantissa_bits;
        const p: i64 = if (f.explicit_leading_bit) mb as i64 else (mb as i64) + 1; // 有效位数
        const bias: i64 = (1 << ((f.exponent_bits - 1) as u6)) - 1;
        const emin = 1 - bias;
        const sign_bit: u128 = if (self.num.neg or self.minus) (1 as u128) << ((mb + f.exponent_bits) as u7) else 0;
        const exp_shift: u7 = mb as u7;
        const inf_bits = sign_bit | ((((1 as u128) << (f.exponent_bits as u7))
            - 1) << exp_shift) | (if (f.explicit_leading_bit) (1 as u128) << ((mb - 1) as u7)
            else 0);
        if (self.num.is_zero()) return sign_bit;
        const n = self.num.abs();
        const d = self.den;
        // e = floor(log2(n / d))：先按位数估，差一位时修正
        var e = (n.bit_len() as i64) - (d.bit_len() as i64);
        if (shift_cmp(n, d, e) < 0) e -= 1;
        if (e > bias) return inf_bits;
        // 这一档的 ulp 是 2^q；m = n / d / 2^q 舍入成整数
        var q = #max(e, emin) - (p - 1);
        var num = n;
        var den = d;
        if (q < 0) num = num.shl((-q) as u64) else den = den.shl(q as u64);
        const qr = num.divmod(den);
        var m = qr.q;
        const twice = qr.r.shl(1);
        const c = twice.cmp(den);
        if (c > 0 or (c == 0 and m.is_odd())) m = m + 1;
        if (m.bit_len() as i64 > p) { // 进位进到了下一档（1.111… 舍成 10.000…）
            m = m.shr(1);
            q += 1;
        }
        const mv = m.to(u128).!;
        const top = m.bit_len() as i64;
        if (top == p) { // 正规数
            const ex = q + p - 1;
            if (ex > bias) return inf_bits;
            const field = if (f.explicit_leading_bit) mv else mv & (((1 as u128) << (mb as u7)) - 1);
            return sign_bit | (((ex + bias) as u128) << exp_shift) | field;
        }
        return sign_bit | mv; // 次正规数（指数位是 0）
    }

    // 最接近的 f64
    pub fn to_f64(self: RatBig) f64 {
        return #bit_cast(f64, #trunc(u64, self.to_float_bits(f64_format)));
    }

    // ------------------------------------------------------------ 写

    pub fn format(self: RatBig, w: io.Writer, spec: fmt.Spec) !void {
        const sign_text = if (self.num.neg) "-" else if (spec.plus) "+" else "";
        const a = self.num.arena;
        if (spec.exponent)
            return fmt.write_numeric(
                w, sign_text, self.abs().scientific(if (spec.has_precision) spec.precision else 15), spec
            );
        if (spec.has_precision) return fmt.write_numeric(w, sign_text, self.abs().decimal(spec.precision), spec);
        if (self.den == 1) return fmt.write_numeric(w, sign_text, self.num.digits(10, false), spec);
        // 分母只含 2 和 5：有限小数，位数是两个指数里大的那个
        var d = self.den;
        var twos: u64 = 0;
        var fives: u64 = 0;
        while (!d.is_odd()) {
            d = d.shr(1);
            twos += 1;
        }
        while (true) {
            const qr = d.divmod(IntBig.init(a, 5 as i64));
            if (!qr.r.is_zero()) break;
            d = qr.q;
            fives += 1;
        }
        if (d == 1) return fmt.write_numeric(w, sign_text, self.abs().decimal(#max(twos, fives) as u32), spec);
        const text = fmt.alloc_print(a.allocator(), $"{self.num.abs()}/{self.den}");
        return fmt.write_numeric(w, sign_text, text, spec);
    }

    // 不是负的值写成 d.ddde±N，小数点后 places 位：多大多小都行，不经过 f64
    fn scientific(self: RatBig, places: u32) []const u8 {
        const a = self.num.arena;
        const al = a.allocator();
        if (self.is_zero()) return fmt.alloc_print(al, $"{self.decimal(places)}e0");
        const ten = IntBig.init(a, 10 as i64);
        // 先照二进制的位数估 10 的几次方，差一点的挪过来
        var e = (((self.num.bit_len() as i64) - (self.den.bit_len() as i64)) * 30103).div_floor(100000);
        while (true) {
            const up = if (e < 0) #abs(e) as u64 else 0;
            const down = if (e > 0) e as u64 else 0;
            const m = RatBig.from_ints(self.num * ten ** up, self.den * ten ** down); // 该在 [1, 10) 里
            if (m < 1) { e -= 1; continue; }
            if (!(m < 10)) { e += 1; continue; }
            const s = m.decimal(places);
            if (!s.starts_with("10")) return fmt.alloc_print(al, $"{s}e{e}");
            return fmt.alloc_print(al, $"{RatBig.from_ints(ten, ten).decimal(places)}e{e + 1}"); // 9.99… 进上去了
        }
    }

    // 不是负的值写成 places 位小数（就近、一样近取偶）
    fn decimal(self: RatBig, places: u32) []const u8 {
        const a = self.num.arena;
        const scaled = self.num * IntBig.init(a, 10 as i64) ** places;
        const qr = scaled.divmod(self.den);
        var q = qr.q;
        const c = qr.r.shl(1).cmp(self.den);
        if (c > 0 or (c == 0 and q.is_odd())) q = q + 1;
        const ds = q.digits(10, false);
        if (places == 0) return ds;
        // 补到至少 places + 1 位，倒数第 places 位前加小数点
        const width = #max(ds.len, (places as usize) + 1);
        const out = mem.alloc(a.allocator(), u8, width + 1);
        const pad_zeros = width - ds.len;
        for k in [0..pad_zeros) { out[k] = '0'; }
        for ch, k in ds, [0..) { out[pad_zeros + k] = ch; }
        const int_len = width - places;
        var k = width;
        while (k > int_len) : (k -= 1) out[k] = out[k - 1];
        out[int_len] = '.';
        return out;
    }
};

// 按浮点类型选格式（编译期知道条件的 if 只查走得到的那支）
fn float_format(T: type) Format {
    if (T == f32) {
        return f32_format;
    } else if (T == f64) {
        return f64_format;
    } else if (T == f16) {
        return f16_format;
    } else if (T == bf16) {
        return bf16_format;
    } else if (T == f80) {
        return f80_format;
    } else {
        return f128_format;
    }
}

fn float_bits(v: $T) u128 {
    if (T == f32) {
        return #bit_cast(u32, v);
    } else if (T == f64) {
        return #bit_cast(u64, v);
    } else if (T == f80) {
        return #bit_cast(u80, v);
    } else if (T == f128) {
        return #bit_cast(u128, v);
    } else {
        return #bit_cast(u16, v); // f16、bf16
    }
}

// acc × base^len + 这几位数字
fn push_digits(arena: *mem.Arena, acc: IntBig, ds: []const u8, base: u64) IntBig {
    var v: u64 = 0;
    var mul: i64 = 1;
    for ch in ds {
        const d: u64 = if (ch >= '0' and ch <= '9') ch - '0'
            else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10
            else ch - 'A' + 10;
        v = v * base + d;
        mul *= base as i64;
    }
    return acc * IntBig.init(arena, mul) + IntBig.init(arena, v);
}

// ---------------------------------------------------------------- 测试（舍入到六种格式、四则和 Python 的分数对过，见 docs/std.md 第 4 节；这里是边上的）

import std.core.testing;

test "RatBig：解析小数、十六进制浮点、分数，写法" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const s = fmt.alloc_print(
        arena.allocator(),
        $"{RatBig.parse(&arena, "1_000.25").!} {RatBig.parse(&arena, ".5").!} {RatBig.parse(&arena, "-2.5e+3").!} {RatBig.parse(&arena, "0x1.8p3").!} {RatBig.parse(&arena, "6/-4").!} {RatBig.parse(&arena, "1/3").!:.4} {RatBig.parse(&arena, "2.5").!:.0}"
    );
    try #expect(s == "1000.25 0.5 -2500 12 -1.5 0.3333 2"); // -3/2 是有限小数，写成小数
    try #expect(RatBig.parse(&arena, "1.2.3") == null
        and RatBig.parse(&arena, "0x1.8") == null
        and RatBig.parse(&arena, "1e") == null
        and RatBig.parse(&arena, "1/0") == null);
    try #expect(RatBig.parse(&arena, "1e100001") == null);
}

test "RatBig：科学计数，f64 装不下的也写得出" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "12345", "1.234e4" },
        .{ "0.00012355", "1.236e-4" },
        .{ "9.9996", "1.000e1" },
        .{ "-0.99996", "-1.000e0" },
        .{ "0", "0.000e0" },
        .{ "1e400", "1.000e400" },
        .{ "-7e-500", "-7.000e-500" },
        .{ "10", "1.000e1" },
        .{ "1/3", "3.333e-1" },
        .{ "99.999999", "1.000e2" }
    };
    for x in cases {
        const r = RatBig.parse(&arena, x[0]).!;
        const got = fmt.alloc_print(a, $"{r:.3e}");
        try #expect(got == x[1]);
    }
    try #expect(fmt.alloc_print(a, $"{RatBig.parse(&arena, "2/3").!:e}") == "6.666666666666667e-1");
}

test "RatBig：舍入成二进制浮点（就近、一样近取偶，次正规数、溢出）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const tenth = RatBig.parse(&arena, "0.1").!;
    try #expect(tenth.to_float_bits(f16_format) == 0x2e66
        and tenth.to_float_bits(f32_format) == 0x3dcccccd
        and tenth.to_f64() == 0.1);
    try #expect(tenth.to_float_bits(f80_format) == 0x3ffb_cccc_cccc_cccc_cccd
        and tenth.to_float_bits(f128_format) == 0x3ffb_9999_9999_9999_9999_9999_9999_999a);
    try #expect(RatBig.parse(&arena, "65520").!.to_float_bits(f16_format) == 0x7c00); // 正好在 65504 和下一档中间：取偶进到无穷
    const zero = RatBig.init(&arena, 0 as i32).!;
    try #expect(#bit_cast(u64, (-zero).to_f64()) == 1 << 63
        and #bit_cast(u64, (-(-zero)).to_f64()) == 0
        and -zero == zero);
    try #expect(RatBig.parse(&arena, "0x1p-24").!.to_float_bits(f16_format) == 1
        and RatBig.parse(&arena, "0x1p-26").!.to_float_bits(f16_format) == 0);
    try #expect(RatBig.parse(&arena, "-1e400").!.to_f64() == -#bit_cast(f64, (0x7ff0_0000_0000_0000 as u64)));
    try #expect(RatBig.init(&arena, 0.1 as f64).! == RatBig.parse(
        &arena, "0.1000000000000000055511151231257827021181583404541015625"
    ).!);
}
