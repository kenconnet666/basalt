//*
任意精度的二进制浮点 FloatBig（std.md 第 4 节、数的类型 ⑤；std.core.math 转出：math.FloatBig）：带符号的尾数（IntBig）× 2^exp，
每个值带着自己的精度（尾数至多 prec 位），同 IntBig 绑在一块 arena 上、带运算符、值不改。规矩（自己定的，参考 Go 的 big.Float）：
  每步先精确地算（或者多算两位、再记下后面还有没有 1），再舍入到结果的精度一次（就近、一样近取偶）；结果的精度是两边大的那个；
  指数是 i64（不溢出），没有无穷和 NaN（除以 0、负数开方是 panic）；尾数总是去掉末尾的 0（同一个值只有一种写法）。
  写出来（{x}）是最短的、按这个精度读回来还是它的十进制，{x:.N} 是 N 位小数。

    const two = math.FloatBig.init(&arena, 2 as i64, 200);
    io.println($"{two.sqrt()}");          // 1.41421356237309504880168872420969807856967187537694807317668
*//

import std.core.mem;
import std.core.io;
import std.core.fmt;
import .big_int.{IntBig};
import .big_rat.{RatBig};
import .big_decimal.{DecimalBig};

pub const default_prec: u32 = 256;

pub const FloatBig = struct {
    mant: IntBig, // 带符号；最低位是 1（或者是 0）
    exp: i64 = 0, // 值 = mant × 2^exp
    prec: u32 = default_prec, // 尾数至多这么多位

    // ------------------------------------------------------------ 造

    // 整数（任何整数类型），舍入到 prec 位
    pub fn init(arena: *mem.Arena, v: $T, prec: u32) FloatBig {
        const m = IntBig.init(arena, v);
        return round_to(m.neg, m.abs(), 0, false, prec);
    }

    // f64（或别的浮点）的精确值，舍入到 prec 位
    pub fn from_float(arena: *mem.Arena, v: f64, prec: u32) FloatBig {
        const r = RatBig.init(arena, v) orelse #panic("FloatBig: NaN or infinity");
        return FloatBig.from_rat(r, prec);
    }

    // 有理数舍入到 prec 位
    pub fn from_rat(r: RatBig, prec: u32) FloatBig {
        const a = r.num.arena;
        if (r.is_zero()) return .{ .mant = IntBig.zero(a), .prec };
        const n = r.num.abs();
        // e = floor(log2(n / d))，q = n × 2^(prec + 1 - e) / d 有 prec + 2 位
        var e = (n.bit_len() as i64) - (r.den.bit_len() as i64);
        if (shift_cmp(n, r.den, e) < 0) e -= 1;
        const k = (prec as i64) + 1 - e;
        const num = if (k >= 0) n.shl(k as u64) else n;
        const den = if (k < 0) r.den.shl((-k) as u64) else r.den;
        const qr = num.divmod(den);
        return round_to(r.num.neg, qr.q, -k, !qr.r.is_zero(), prec);
    }

    // "3.14159"、"1e-30"、"0x1.8p3"、"1/3"：精确的值舍入到 prec 位
    pub fn parse(arena: *mem.Arena, text: []const u8, prec: u32) ?FloatBig {
        const r = RatBig.parse(arena, text) orelse return null;
        return FloatBig.from_rat(r, prec);
    }

    pub fn to_rat(self: FloatBig) RatBig {
        const a = self.mant.arena;
        const one = IntBig.init(a, 1 as i64);
        if (self.exp >= 0) return .{ .num = self.mant.shl(self.exp as u64), .den = one };
        return .{ .num = self.mant, .den = one.shl((-self.exp) as u64) }; // 尾数是奇数：已经约到最简
    }

    // 最接近的 f64（太大是无穷、太小是 0）
    pub fn to_f64(self: FloatBig) f64 {
        if (self.mant.is_zero()) return 0;
        const top = self.exp + (self.mant.bit_len() as i64);
        if (top > 1100) return if (self.mant.neg) -#bit_cast(f64, (0x7ff0_0000_0000_0000 as u64)) else #bit_cast(f64, (0x7ff0_0000_0000_0000 as u64));
        if (top < -1100) return if (self.mant.neg) -0.0 else 0.0;
        return self.to_rat().to_f64();
    }

    // ------------------------------------------------------------ 看

    pub fn is_zero(self: FloatBig) bool {
        return self.mant.is_zero();
    }

    pub fn sign(self: FloatBig) i32 {
        return self.mant.sign();
    }

    // 换一个精度（舍入）
    pub fn with_prec(self: FloatBig, prec: u32) FloatBig {
        return round_to(self.mant.neg, self.mant.abs(), self.exp, false, prec);
    }

    // ------------------------------------------------------------ 算

    pub fn negate(self: FloatBig) FloatBig {
        return .{ .mant = self.mant.negate(), .exp = self.exp, .prec = self.prec };
    }

    pub fn abs(self: FloatBig) FloatBig {
        return .{ .mant = self.mant.abs(), .exp = self.exp, .prec = self.prec };
    }

    pub fn add(a: FloatBig, b: FloatBig) FloatBig {
        const prec = #max(a.prec, b.prec);
        if (a.is_zero()) return b.with_prec(prec);
        if (b.is_zero()) return a.with_prec(prec);
        const ta = a.exp + (a.mant.bit_len() as i64);
        const tb = b.exp + (b.mant.bit_len() as i64);
        const big = if (ta >= tb) a else b;
        const small = if (ta >= tb) b else a;
        if (#max(ta, tb) - #min(ta, tb) > (prec as i64) + 2) {
            // 小的那个连舍入的位都碰不到：大的多留 prec + 3 位，往小的那边挪一点（后面还有 1）
            const k: u64 = prec + 3;
            var m = big.mant.abs().shl(k);
            if (big.mant.neg != small.mant.neg) m = m - 1;
            return round_to(big.mant.neg, m, big.exp - (k as i64), true, prec);
        }
        const e = #min(a.exp, b.exp);
        const s = (a.mant << ((a.exp - e) as u64)) + (b.mant << ((b.exp - e) as u64));
        return round_to(s.neg, s.abs(), e, false, prec);
    }

    pub fn sub(a: FloatBig, b: FloatBig) FloatBig {
        return a + (-b);
    }

    pub fn mul(a: FloatBig, b: FloatBig) FloatBig {
        const p = a.mant * b.mant;
        return round_to(p.neg, p.abs(), a.exp + b.exp, false, #max(a.prec, b.prec));
    }

    // 除以 0 是 panic
    pub fn div(a: FloatBig, b: FloatBig) FloatBig {
        if (b.is_zero()) #panic("FloatBig: division by zero");
        const prec = #max(a.prec, b.prec);
        if (a.is_zero()) return .{ .mant = a.mant, .prec };
        // 商至少 prec + 2 位：被除数先左移 k 位
        const k = #max(0, (prec as i64) + 2 + (b.mant.bit_len() as i64) - (a.mant.bit_len() as i64) + 1);
        const qr = a.mant.abs().shl(k as u64).divmod(b.mant.abs());
        return round_to(a.mant.neg != b.mant.neg, qr.q, a.exp - b.exp - k, !qr.r.is_zero(), prec);
    }

    // 平方根（负数是 panic）
    pub fn sqrt(self: FloatBig) FloatBig {
        if (self.mant.neg) #panic("FloatBig: square root of a negative number");
        if (self.is_zero()) return self;
        // m × 2^e，把 m 左移 k 位让它有 2(prec + 2) 位以上、指数是偶数，再开整数的平方根
        const m = self.mant;
        var k = #max(0, 2 * ((self.prec as i64) + 2) - (m.bit_len() as i64));
        if (((self.exp - k) & 1) != 0) k += 1;
        const big = m.shl(k as u64);
        const r = isqrt(big);
        return round_to(false, r, (self.exp - k) / 2, !(r * r == big), self.prec);
    }

    pub fn cmp(a: FloatBig, b: FloatBig) i32 {
        const sa = a.sign();
        const sb = b.sign();
        if (sa != sb) return if (sa < sb) -1 else 1;
        if (sa == 0) return 0;
        const ta = a.exp + (a.mant.bit_len() as i64);
        const tb = b.exp + (b.mant.bit_len() as i64);
        if (ta != tb) return if ((ta < tb) == (sa > 0)) -1 else 1;
        const e = #min(a.exp, b.exp);
        return a.mant.shl((a.exp - e) as u64).cmp(b.mant.shl((b.exp - e) as u64));
    }

    fn of(self: FloatBig, v: i64) FloatBig {
        return FloatBig.init(self.mant.arena, v, self.prec);
    }

    // ------------------------------------------------------------ 运算符（和 i64 混着写：两边都有；i64 按另一边的精度）

    pub fn operator+(a: FloatBig, b: FloatBig) FloatBig { return a.add(b); }
    pub fn operator+(a: FloatBig, b: i64) FloatBig { return a.add(a.of(b)); }
    pub fn operator+(a: i64, b: FloatBig) FloatBig { return b.of(a).add(b); }
    pub fn operator-(a: FloatBig, b: FloatBig) FloatBig { return a.sub(b); }
    pub fn operator-(a: FloatBig, b: i64) FloatBig { return a.sub(a.of(b)); }
    pub fn operator-(a: i64, b: FloatBig) FloatBig { return b.of(a).sub(b); }
    pub fn operator-(a: FloatBig) FloatBig { return a.negate(); }
    pub fn operator*(a: FloatBig, b: FloatBig) FloatBig { return a.mul(b); }
    pub fn operator*(a: FloatBig, b: i64) FloatBig { return a.mul(a.of(b)); }
    pub fn operator*(a: i64, b: FloatBig) FloatBig { return b.of(a).mul(b); }
    pub fn operator/(a: FloatBig, b: FloatBig) FloatBig { return a.div(b); }
    pub fn operator/(a: FloatBig, b: i64) FloatBig { return a.div(a.of(b)); }
    pub fn operator/(a: i64, b: FloatBig) FloatBig { return b.of(a).div(b); }
    pub fn operator==(a: FloatBig, b: FloatBig) bool { return a.cmp(b) == 0; }
    pub fn operator==(a: FloatBig, b: i64) bool { return a.cmp(a.of(b)) == 0; }
    pub fn operator<(a: FloatBig, b: FloatBig) bool { return a.cmp(b) < 0; }
    pub fn operator<(a: FloatBig, b: i64) bool { return a.cmp(a.of(b)) < 0; }
    pub fn operator<(a: i64, b: FloatBig) bool { return b.of(a).cmp(b) < 0; }

    // ------------------------------------------------------------ 写

    // {x}：最短的、按这个精度读回来还是它的十进制；{x:.N}：N 位小数（精确的值舍入）
    pub fn format(self: FloatBig, w: io.Writer, spec: fmt.Spec) io.Error!void {
        const r = self.to_rat();
        const exact = DecimalBig.from_rat(r, 0); // 尾数 × 2^exp 总是有限小数
        if (spec.has_precision) return exact.round(spec.precision as i64).format(w, spec);
        if (self.is_zero()) return exact.format(w, spec);
        // 位数二分：n 位能读回来，n + 1 位也能（离得更近）
        var lo: u32 = 1;
        var hi: u32 = (self.prec * 30103) / 100000 + 2;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (FloatBig.from_rat(exact.round_digits(mid).to_rat(), self.prec) == self) hi = mid else lo = mid + 1;
        }
        return exact.round_digits(lo).strip().format(w, spec);
    }
};

// ---------------------------------------------------------------- 舍入、小工具

// mag × 2^exp（mag 不是负的；sticky：mag 的最低位以下还有 1——这时 mag 至少有 prec + 2 位）舍入到 prec 位，去掉末尾的 0
fn round_to(neg: bool, mag0: IntBig, exp0: i64, sticky: bool, prec: u32) FloatBig {
    var mag = mag0;
    var exp = exp0;
    const n = mag.bit_len();
    if (n == 0) return .{ .mant = mag, .prec };
    if (n > prec) {
        var drop = n - prec;
        var q = mag.shr(drop);
        const half = mag.shr(drop - 1).is_odd();
        const rest = sticky or !(mag.shr(drop - 1).shl(drop - 1) == mag);
        if (half and (rest or q.is_odd())) q = q + 1;
        if (q.bit_len() > prec) { // 进位进到了下一位：一定是偶数，右移一位是精确的
            q = q.shr(1);
            drop += 1;
        }
        mag = q;
        exp += drop as i64;
    }
    // 去掉末尾的 0
    var tz: u64 = 0;
    while (!mag.shr(tz).is_odd()) tz += 1;
    if (tz > 0) {
        mag = mag.shr(tz);
        exp += tz as i64;
    }
    return .{ .mant = if (neg) mag.negate() else mag, .exp, .prec };
}

// n 和 d × 2^e 比大小
fn shift_cmp(n: IntBig, d: IntBig, e: i64) i32 {
    if (e >= 0) return n.cmp(d.shl(e as u64));
    return n.shl((-e) as u64).cmp(d);
}

// floor(sqrt(n))（牛顿法，从比答案大的 2^ceil(位数 / 2) 开始往下）
fn isqrt(n: IntBig) IntBig {
    var x = IntBig.init(n.arena, 1 as i64).shl((n.bit_len() + 1) / 2);
    while (true) {
        const y = (x + n / x) >> 1;
        if (!(y < x)) return x;
        x = y;
    }
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn same(x: FloatBig, spec: fmt.Spec, want: []const u8) bool {
    var buf: [400]u8 = undefined;
    var w = io.FixedWriter.init(&buf);
    x.format(w.writer(), spec) catch return false;
    return w.written() == want;
}

test "FloatBig：精度、四则、开方、比较、写法" {
    var arena = mem.Arena.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const a = &arena;
        const two = FloatBig.init(a, 2 as i64, 200);
        #expect(same(two.sqrt(), .{}, "1.41421356237309504880168872420969807856967187537694807317668")) catch |err| return err;
        const third = FloatBig.init(a, 1 as i64, 53) / 3;
        #expect(third.to_f64() == 1.0 / 3.0 and same(third, .{}, "0.3333333333333333")) catch |err| return err; // 53 位就是 f64
        const tenth = FloatBig.parse(a, "0.1", 64).?;
        #expect(same(tenth, .{}, "0.1") and same(tenth, .{ .precision = 25, .has_precision = true }, "0.1000000000000000000013553")) catch |err| return err;
        const big = FloatBig.parse(a, "1e1000", 100).?;
        #expect(big > two and (big - big).is_zero() and (big + 1 - big).is_zero()) catch |err| return err; // 1 碰不到 100 位的舍入
        #expect((two * 3 - 1) == 5 and -two < 0 and same(FloatBig.init(a, 7 as i64, 4) / 2, .{}, "3.5")) catch |err| return err;
        #expect(FloatBig.from_float(a, 0.1, 53).to_f64() == 0.1) catch |err| return err;
    };
    const result = run_checks();
    arena.deinit();
    return result;
}
