//*
任意精度的十进制 DecimalBig（std.md 第 4 节、数的类型 ⑤；std.core.math 转出：math.DecimalBig）：带符号的系数（IntBig）× 10^-scale，
同 IntBig 绑在一块 arena 上、带运算符、值不改。规矩（自己定的，同 Java 的 BigDecimal）：
  写的小数位数留着（"2.50" 是 250 × 10^-2，写出来还是 2.50）；加减取大的小数位数、乘法小数位数相加，都精确；
  除法：商是有限小数时精确（取最短的写法），不然按有效数字舍入——div_digits(b, n) 给 n 位，运算符 / 用 34 和两边系数位数之和里大的那个；
  round(s) 舍入到 s 位小数；舍入都是就近、一样近取偶；比较按值（2.50 == 2.5）。和内建的 d64 … d512 的分工：那些宽度固定、按位模式算；这个按值长。

    const price = math.DecimalBig.parse(&arena, "19.99").?;
    const total = price * 3 - math.DecimalBig.parse(&arena, "0.97").?;   // 59.00
    io.println($"{total} {total / 7} {(total / 7).round(2)}");
*//

import std.core.mem;
import std.core.io;
import std.core.fmt;
import .big_int.{IntBig};
import .big_rat.{RatBig};

pub const default_digits: u32 = 34;

pub const DecimalBig = struct {
    coef: IntBig, // 带符号
    scale: i64 = 0, // 值 = coef × 10^-scale（可以是负的：1e100 是 1 × 10^100）

    // ------------------------------------------------------------ 造

    // 整数（任何整数类型）
    pub fn init(arena: *mem.Arena, v: $T) DecimalBig {
        return .{ .coef = IntBig.init(arena, v) };
    }

    // "12.50"、"-3"、"1.5e-7"、"1_000.25"：精确，留着写的小数位数；写错的给 null
    pub fn parse(arena: *mem.Arena, text: []const u8) ?DecimalBig {
        var digits_buf: List8 = .{};
        var s = text;
        var neg = false;
        if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
            neg = s[0] == '-';
            s = s[1..];
        }
        var frac: i64 = 0;
        var point = false;
        var any = false;
        var i: usize = 0;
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
            digits_buf.push(arena, ch);
            if (point) frac += 1;
        }
        if (!any) return null;
        var exp: i64 = 0;
        if (i < s.len) {
            exp = fmt.parse_exponent(s[i + 1 ..], true) orelse return null;
            if (exp > 1_000_000_000 or exp < -1_000_000_000) return null;
        }
        const c = IntBig.parse(arena, digits_buf.items()).?;
        return .{ .coef = if (neg) c.negate() else c, .scale = frac - exp };
    }

    // 有理数：是有限小数时精确（最短的写法），不然舍入到 digits 位有效数字
    pub fn from_rat(r: RatBig, digits: u32) DecimalBig {
        const a = r.num.arena;
        if (r.is_zero()) return .{ .coef = IntBig.zero(a) };
        // 分母只含 2 和 5：有限小数，小数位数是两个指数里大的那个
        var d = r.den;
        var twos: i64 = 0;
        var fives: i64 = 0;
        while (!d.is_odd()) {
            d = d.shr(1);
            twos += 1;
        }
        const five = IntBig.init(a, 5 as i64);
        while (true) {
            const qr = d.divmod(five);
            if (!qr.r.is_zero()) break;
            d = qr.q;
            fives += 1;
        }
        if (d == 1) {
            const s = #max(twos, fives);
            return (DecimalBig{ .coef = r.num * pow10(a, s) / r.den, .scale = s }).strip();
        }
        // 舍入：找 e 使 10^(digits-1) <= |r| × 10^e < 10^digits
        const n = r.num.abs();
        var e: i64 = (digits as i64) - ((decimal_len(n) as i64) - (decimal_len(r.den) as i64)) - 1;
        while (true) {
            const q = round_div(scaled(n, e), scaled(r.den, -e));
            const len = decimal_len(q);
            if (len > digits) {
                e -= 1;
                continue;
            }
            if (len < digits and !q.is_zero()) {
                e += 1;
                continue;
            }
            return .{ .coef = if (r.num.neg) q.negate() else q, .scale = e };
        }
    }

    pub fn to_rat(self: DecimalBig) RatBig {
        const a = self.coef.arena;
        if (self.scale >= 0) return RatBig.from_ints(self.coef, pow10(a, self.scale));
        return .{ .num = self.coef * pow10(a, -self.scale), .den = IntBig.init(a, 1 as i64) };
    }

    pub fn to_f64(self: DecimalBig) f64 {
        return self.to_rat().to_f64();
    }

    // ------------------------------------------------------------ 看

    pub fn is_zero(self: DecimalBig) bool {
        return self.coef.is_zero();
    }

    pub fn sign(self: DecimalBig) i32 {
        return self.coef.sign();
    }

    // ------------------------------------------------------------ 算

    pub fn negate(self: DecimalBig) DecimalBig {
        return .{ .coef = self.coef.negate(), .scale = self.scale };
    }

    pub fn abs(self: DecimalBig) DecimalBig {
        return .{ .coef = self.coef.abs(), .scale = self.scale };
    }

    pub fn add(a: DecimalBig, b: DecimalBig) DecimalBig {
        const s = #max(a.scale, b.scale);
        return .{ .coef = a.at_scale(s) + b.at_scale(s), .scale = s };
    }

    pub fn sub(a: DecimalBig, b: DecimalBig) DecimalBig {
        return a + (-b);
    }

    pub fn mul(a: DecimalBig, b: DecimalBig) DecimalBig {
        return .{ .coef = a.coef * b.coef, .scale = a.scale + b.scale };
    }

    // 有限小数时精确，不然舍入到 digits 位有效数字；除以 0 是 panic
    pub fn div_digits(a: DecimalBig, b: DecimalBig, digits: u32) DecimalBig {
        if (b.is_zero()) #panic("DecimalBig: division by zero");
        return DecimalBig.from_rat(a.to_rat() / b.to_rat(), digits);
    }

    pub fn div(a: DecimalBig, b: DecimalBig) DecimalBig {
        return a.div_digits(b, #max(default_digits, decimal_len(a.coef) + decimal_len(b.coef)));
    }

    // 舍入到 s 位小数（就近、一样近取偶）；s 比现在的大时补 0
    pub fn round(self: DecimalBig, s: i64) DecimalBig {
        const a = self.coef.arena;
        if (s >= self.scale) return .{ .coef = self.at_scale(s), .scale = s };
        const q = round_div(self.coef.abs(), pow10(a, self.scale - s));
        return .{ .coef = if (self.coef.neg) q.negate() else q, .scale = s };
    }

    // 舍入到 n 位有效数字（本来就不多于 n 位的照原样）
    pub fn round_digits(self: DecimalBig, n: u32) DecimalBig {
        const len = decimal_len(self.coef.abs());
        if (len <= n or self.coef.is_zero()) return self;
        return self.round(self.scale - ((len - n) as i64));
    }

    // 去掉末尾的 0（小数位数不小于 0）
    pub fn strip(self: DecimalBig) DecimalBig {
        const a = self.coef.arena;
        var c = self.coef;
        var s = self.scale;
        const ten = IntBig.init(a, 10 as i64);
        while (s > 0 and !c.is_zero()) {
            const qr = c.divmod(ten);
            if (!qr.r.is_zero()) break;
            c = qr.q;
            s -= 1;
        }
        if (c.is_zero()) s = 0;
        return .{ .coef = c, .scale = s };
    }

    pub fn cmp(a: DecimalBig, b: DecimalBig) i32 {
        const s = #max(a.scale, b.scale);
        return a.at_scale(s).cmp(b.at_scale(s));
    }

    // 系数按小数位数 s（不小于自己的）写出来
    fn at_scale(self: DecimalBig, s: i64) IntBig {
        if (s == self.scale) return self.coef;
        return self.coef * pow10(self.coef.arena, s - self.scale);
    }

    fn of(self: DecimalBig, v: i64) DecimalBig {
        return DecimalBig.init(self.coef.arena, v);
    }

    // ------------------------------------------------------------ 运算符（和 i64 混着写：两边都有）

    pub fn operator+(a: DecimalBig, b: DecimalBig) DecimalBig { return a.add(b); }
    pub fn operator+(a: DecimalBig, b: i64) DecimalBig { return a.add(a.of(b)); }
    pub fn operator+(a: i64, b: DecimalBig) DecimalBig { return b.of(a).add(b); }
    pub fn operator-(a: DecimalBig, b: DecimalBig) DecimalBig { return a.sub(b); }
    pub fn operator-(a: DecimalBig, b: i64) DecimalBig { return a.sub(a.of(b)); }
    pub fn operator-(a: i64, b: DecimalBig) DecimalBig { return b.of(a).sub(b); }
    pub fn operator-(a: DecimalBig) DecimalBig { return a.negate(); }
    pub fn operator*(a: DecimalBig, b: DecimalBig) DecimalBig { return a.mul(b); }
    pub fn operator*(a: DecimalBig, b: i64) DecimalBig { return a.mul(a.of(b)); }
    pub fn operator*(a: i64, b: DecimalBig) DecimalBig { return b.of(a).mul(b); }
    pub fn operator/(a: DecimalBig, b: DecimalBig) DecimalBig { return a.div(b); }
    pub fn operator/(a: DecimalBig, b: i64) DecimalBig { return a.div(a.of(b)); }
    pub fn operator/(a: i64, b: DecimalBig) DecimalBig { return b.of(a).div(b); }
    pub fn operator==(a: DecimalBig, b: DecimalBig) bool { return a.cmp(b) == 0; }
    pub fn operator==(a: DecimalBig, b: i64) bool { return a.cmp(a.of(b)) == 0; }
    pub fn operator<(a: DecimalBig, b: DecimalBig) bool { return a.cmp(b) < 0; }
    pub fn operator<(a: DecimalBig, b: i64) bool { return a.cmp(a.of(b)) < 0; }
    pub fn operator<(a: i64, b: DecimalBig) bool { return b.of(a).cmp(b) < 0; }

    // ------------------------------------------------------------ 写

    // {d}：带上自己的小数位数（2.50）；{d:.N}：舍入到 N 位小数；宽度、对齐、补 0、+ 同数
    pub fn format(self: DecimalBig, w: io.Writer, spec: fmt.Spec) io.Error!void {
        const v = if (spec.has_precision) self.round(spec.precision as i64) else self;
        const sign_text = if (v.coef.neg) "-" else if (spec.plus) "+" else "";
        const a = v.coef.arena;
        const ds = v.coef.digits(10, false);
        if (v.scale <= 0) { // 整数：系数后面补 -scale 个 0
            var out: List8 = .{};
            out.append(a, ds);
            for _ in [0 .. (-v.scale) as usize) { out.push(a, '0'); }
            return fmt.write_numeric(w, sign_text, out.items(), spec);
        }
        const s = v.scale as usize;
        var out: List8 = .{};
        if (ds.len <= s) { // 0.00ddd
            out.append(a, "0.");
            for _ in [0 .. s - ds.len) { out.push(a, '0'); }
            out.append(a, ds);
        } else {
            out.append(a, ds[0 .. ds.len - s]);
            out.push(a, '.');
            out.append(a, ds[ds.len - s ..]);
        }
        return fmt.write_numeric(w, sign_text, out.items(), spec);
    }
};

// ---------------------------------------------------------------- 小工具

fn pow10(a: *mem.Arena, k: i64) IntBig {
    return IntBig.init(a, 10 as i64) ** (k as u64);
}

// v × 10^e（e 是负的时不乘：调用方把 10^-e 乘到另一边）
fn scaled(v: IntBig, e: i64) IntBig {
    return if (e > 0) v * pow10(v.arena, e) else v;
}

// num / den（都不是负的），就近、一样近取偶
fn round_div(num: IntBig, den: IntBig) IntBig {
    const qr = num.divmod(den);
    const c = qr.r.shl(1).cmp(den);
    if (c > 0 or (c == 0 and qr.q.is_odd())) return qr.q + 1;
    return qr.q;
}

// 十进制的位数（0 是 1）
fn decimal_len(v: IntBig) u32 {
    return v.digits(10, false).len as u32;
}

// 在 arena 里长的字节串
const List8 = struct {
    buf: []u8 = &.{},
    len: usize = 0,

    fn push(self: *List8, a: *mem.Arena, c: u8) void {
        if (self.len == self.buf.len) {
            const nb = mem.alloc(a.allocator(), u8, #max(16, self.buf.len * 2)).!;
            for i in [0..self.len) { nb[i] = self.buf[i]; }
            self.buf = nb;
        }
        self.buf[self.len] = c;
        self.len += 1;
    }

    fn append(self: *List8, a: *mem.Arena, s: []const u8) void {
        for c in s { self.push(a, c); }
    }

    fn items(self: *const List8) []const u8 {
        return self.buf[0..self.len];
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn dec(a: *mem.Arena, s: []const u8) DecimalBig {
    return DecimalBig.parse(a, s).?;
}

fn same(a: *mem.Arena, x: DecimalBig, spec: fmt.Spec, want: []const u8) bool {
    var buf: [400]u8 = undefined;
    var w = io.FixedWriter.init(&buf);
    x.format(w.writer(), spec) catch return false;
    _ = a;
    return w.written() == want;
}

test "DecimalBig：留着小数位数、加减乘精确、除法、舍入、比较" {
    var arena = mem.Arena.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const a = &arena;
        const price = dec(a, "19.99");
        const total = price * 3 - dec(a, "0.97");
        #expect(same(a, total, .{}, "59.00") and same(a, dec(a, "2.50"), .{}, "2.50") and dec(a, "2.50") == dec(a, "2.5")) catch |err| return err;
        #expect(same(a, dec(a, "1") / dec(a, "8"), .{}, "0.125") and same(a, dec(a, "6.00") / 3, .{}, "2")) catch |err| return err;
        #expect(same(a, dec(a, "1") / 3, .{}, "0.3333333333333333333333333333333333")) catch |err| return err; // 34 位有效数字
        #expect(same(a, (dec(a, "2") / 3).round(2), .{}, "0.67") and same(a, dec(a, "2.5").round(0), .{}, "2") and same(a, dec(a, "-2.5").round(0), .{}, "-2")) catch |err| return err;
        #expect(same(a, dec(a, "1").div_digits(dec(a, "7"), 5), .{}, "0.14286") and same(a, dec(a, "1.5e3"), .{}, "1500") and same(a, dec(a, "1.5e-3"), .{}, "0.0015")) catch |err| return err;
        #expect(dec(a, "-0.1") < 0 and dec(a, "100") > dec(a, "99.999") and same(a, total, .{ .precision = 1, .has_precision = true }, "59.0")) catch |err| return err;
        #expect(DecimalBig.parse(a, "1.2.3") == null and DecimalBig.parse(a, "") == null and same(a, dec(a, "123.4500").strip(), .{}, "123.45")) catch |err| return err;
        #expect(dec(a, "0.1").to_f64() == 0.1 and same(a, DecimalBig.from_rat(RatBig.parse(a, "1/3").?, 5), .{}, "0.33333")) catch |err| return err;
    };
    const result = run_checks();
    arena.deinit();
    return result;
}
