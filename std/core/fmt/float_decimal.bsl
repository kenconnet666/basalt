//*
浮点解析的慢路径（parse.bsl 的 parse_float 给 f16 / bf16 / f80 / f128 用）：Nigel Tao 和 Ken Thompson 的 Simple Decimal Conversion——
十进制大数（定长的数字缓冲）左移右移到 [1/2, 1)，再移出尾数位舍入（就近、一样近取偶），永远是正确舍入。
照 Zig 的 lib/std/fmt/parse_float/decimal.zig、convert_slow.zig 移植（MIT），按 float_wide.Format 参数化（Zig 没有的 bf16 也能用），尾数统一用 u128；
左移新增几位不查 5 的幂的表：按上界写，开头多出来的 0 再挪掉。
*//

import .float_wide.{Format};

const one: u128 = 1;
const max_shift: u32 = 60; // 一次右移最多几位（u128 里 10 × 2^60 装得下）
const powers = [19]u8{ 0, 3, 6, 9, 13, 16, 19, 23, 26, 29, 33, 36, 39, 43, 46, 49, 53, 56, 59 }; // 小数点离 0 有 n 位时一次移几位

fn get_shift(n: usize) u32 {
    return if (n < powers.len) powers[n] else max_shift;
}

// 量级上限：f16 / bf16 / f32 / f64 一档、f80 / f128 一档（Zig 的 Decimal(T) 按尾数是 u64 还是 u128 分）。
// max_digits 是精确表示一个这种浮点要的十进制位数（f64 767、f128 11563，各加 1）
const Limits = struct { max_digits: usize, dp_range: i32, min_exp: i32, max_exp: i32, max_dec: i32 };
const narrow = Limits{ .max_digits = 768, .dp_range = 2047, .min_exp = -324, .max_exp = 310, .max_dec = 18 };
const wide = Limits{ .max_digits = 11564, .dp_range = 32767, .min_exp = -4966, .max_exp = 4934, .max_dec = 37 };
const spare = 64; // 左移按上界写，缓冲多留的（一次至多新增 ⌊113 × log10 2⌋ + 1 = 35 位）

// 0.d1 d2 d3 … × 10^dp，数字在 d[0..n)
const Dec = struct {
    lim: Limits,
    n: usize = 0,
    dp: i32 = 0,
    truncated: bool = false, // 超过 max_digits 的位里有不是 0 的
    d: [11564 + spare]u8 = undefined,

    fn add_digit(self: *Dec, x: u8) void {
        if (self.n < self.lim.max_digits) self.d[self.n] = x;
        self.n += 1;
    }

    fn trim(self: *Dec) void {
        while (self.n != 0 and self.d[self.n - 1] == 0) self.n -= 1;
    }

    // s 是 parse.bsl 的 scan 查过的写法（不带正负号）：数字[.数字][e[+-]数字]
    fn parse(self: *Dec, s: []const u8) void {
        var i: usize = 0;
        while (i < s.len and s[i] == '0') i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') {
            self.add_digit(s[i] - '0');
            i += 1;
        }
        if (i < s.len and s[i] == '.') {
            i += 1;
            const marker = i;
            if (self.n == 0) {
                while (i < s.len and s[i] == '0') i += 1;
            }
            while (i < s.len and s[i] >= '0' and s[i] <= '9') {
                self.add_digit(s[i] - '0');
                i += 1;
            }
            self.dp = (marker as i32) - (i as i32);
        }
        if (self.n != 0) {
            // 末尾的 0 不算有效数字：挪进小数点
            var tz: usize = 0;
            var j = i;
            while (j > 0) {
                j -= 1;
                if (s[j] == '0') {
                    tz += 1;
                } else if (s[j] != '.') {
                    break;
                }
            }
            self.dp += tz as i32;
            self.n -= tz;
            self.dp += self.n as i32;
            if (self.n > self.lim.max_digits) {
                self.truncated = true;
                self.n = self.lim.max_digits;
            }
        }
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            i += 1;
            var neg = false;
            if (i < s.len and (s[i] == '-' or s[i] == '+')) {
                neg = s[i] == '-';
                i += 1;
            }
            var e: i32 = 0;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') {
                if (e < 0x10000) e = 10 * e + ((s[i] - '0') as i32);
                i += 1;
            }
            self.dp += if (neg) -e else e;
        }
    }

    // 取整数部分（小数点前的位），按后面的位舍入（一样近取偶；截断过的算大于一半）
    fn round(self: *const Dec) u128 {
        if (self.n == 0 or self.dp < 0) return 0;
        if (self.dp > self.lim.max_dec) return ~(0 as u128);
        const dp = self.dp as usize;
        var v: u128 = 0;
        for i in [0..dp) {
            v *= 10;
            if (i < self.n) v += self.d[i] as u128;
        }
        var up = false;
        if (dp < self.n) {
            up = self.d[dp] >= 5;
            if (self.d[dp] == 5 and dp + 1 == self.n) up = self.truncated or (dp != 0 and (self.d[dp - 1] & 1) != 0);
        }
        return if (up) v + 1 else v;
    }

    // 乘 2^shift：从低位往高位写，新增的位数按上界 ⌊shift × log10 2⌋ + 1 留，少了的话把开头的空位挪掉
    fn left_shift(self: *Dec, shift: u32) void {
        if (self.n == 0) return;
        const up = (shift as usize) * 30103 / 100000 + 1;
        var r = self.n;
        var w = self.n + up;
        var acc: u128 = 0;
        while (r != 0) {
            r -= 1;
            w -= 1;
            acc += (self.d[r] as u128) << (shift as u7);
            const q = acc / 10;
            self.d[w] = (acc - q * 10) as u8;
            acc = q;
        }
        while (acc > 0) {
            w -= 1;
            const q = acc / 10;
            self.d[w] = (acc - q * 10) as u8;
            acc = q;
        }
        var total = self.n + up;
        if (w > 0) {
            for i in [0 .. total - w) {
                self.d[i] = self.d[i + w];
            }
            total -= w;
        }
        self.dp += (total - self.n) as i32;
        self.n = total;
        if (self.n > self.lim.max_digits) {
            for i in [self.lim.max_digits..self.n) {
                if (self.d[i] != 0) self.truncated = true;
            }
            self.n = self.lim.max_digits;
        }
        self.trim();
    }

    // 乘 2^-shift
    fn right_shift(self: *Dec, shift: u32) void {
        const sh = shift as u7;
        var r: usize = 0;
        var w: usize = 0;
        var acc: u128 = 0;
        while ((acc >> sh) == 0) {
            if (r < self.n) {
                acc = 10 * acc + (self.d[r] as u128);
                r += 1;
            } else if (acc == 0) {
                return;
            } else {
                while ((acc >> sh) == 0) {
                    acc *= 10;
                    r += 1;
                }
                break;
            }
        }
        self.dp -= (r as i32) - 1;
        if (self.dp < -self.lim.dp_range) {
            self.n = 0;
            self.dp = 0;
            self.truncated = false;
            return;
        }
        const mask = (one << sh) - 1;
        while (r < self.n) {
            const x = (acc >> sh) as u8;
            acc = 10 * (acc & mask) + (self.d[r] as u128);
            r += 1;
            self.d[w] = x;
            w += 1;
        }
        while (acc > 0) {
            const x = (acc >> sh) as u8;
            acc = 10 * (acc & mask);
            if (w < self.lim.max_digits) {
                self.d[w] = x;
                w += 1;
            } else if (x > 0) {
                self.truncated = true;
            }
        }
        self.n = w;
        self.trim();
    }
};

/// 十进制的写法（不带正负号，已查过语法）正确舍入成格式 f 的位模式（不含符号位）；太大是无穷、太小是 0
pub fn parse_bits(s: []const u8, f: Format) u128 {
    const mb = f.mantissa_bits; // 存的尾数位（f80 含显式的整数位）
    const frac: u32 = if (f.explicit_leading_bit) mb - 1 else mb;
    const eb = f.exponent_bits;
    const min_exp: i32 = 1 - (1 << ((eb - 1) as u5));
    const inf_power: i32 = (1 << (eb as u5)) - 1;
    const inf: u128 = ((inf_power as u128) << (mb as u7)) | (if (f.explicit_leading_bit) one << ((mb - 1) as u7)
        else 0);
    var d = Dec{ .lim = if (eb > 11) wide else narrow };
    d.parse(s);
    if (d.n == 0 or d.dp < d.lim.min_exp) return 0;
    if (d.dp >= d.lim.max_exp) return inf;
    var exp2: i32 = 0;
    while (d.dp > 0) { // 右移到 [1/2, 1)
        const sh = get_shift(d.dp as usize);
        d.right_shift(sh);
        if (d.dp < -d.lim.dp_range) return 0;
        exp2 += sh as i32;
    }
    while (d.dp <= 0) { // 左移到 [1/2, 1)
        var sh: u32 = 0;
        if (d.dp == 0) {
            if (d.d[0] >= 5) break;
            sh = if (d.d[0] <= 1) 2 else 1;
        } else {
            sh = get_shift((-d.dp) as usize);
        }
        d.left_shift(sh);
        if (d.dp > d.lim.dp_range) return inf;
        exp2 -= sh as i32;
    }
    exp2 -= 1; // [1/2, 1) → 二进制格式的 [1, 2)
    while (min_exp + 1 > exp2) { // 非规格化数：再右移
        const n = ((min_exp + 1) - exp2) as u32;
        const sh = if (n > max_shift) max_shift else n;
        d.right_shift(sh);
        exp2 += sh as i32;
    }
    if (exp2 - min_exp >= inf_power) return inf;
    d.left_shift(frac + 1); // 移出隐含位 + 尾数位，舍入
    var m = d.round();
    if (m >= (one << ((frac + 1) as u7))) { // 进位进到了上一位：退一位重来
        d.right_shift(1);
        exp2 += 1;
        m = d.round();
        if (exp2 - min_exp >= inf_power) return inf;
    }
    var power2 = exp2 - min_exp;
    if (m < (one << (frac as u7))) power2 -= 1; // 非规格化数：指数字段是 0
    m &= (one << (mb as u7)) - 1; // 去掉隐含位（f80 的整数位是显式存的，留着）
    return m | ((power2 as u128) << (mb as u7));
}

import .float_wide.{f16_format, bf16_format, f80_format, f128_format, f64_format};

test "慢路径：各格式的边界值（照 Zig 的测试）" {
    try #expect(parse_bits("65504", f16_format) == 0x7bff); // f16 最大
    try #expect(parse_bits("65520", f16_format) == 0x7c00); // 舍入到无穷
    try #expect(parse_bits("0.000000059604645", f16_format) == 1); // f16 最小的非规格化数
    try #expect(parse_bits("1", bf16_format) == 0x3f80);
    try #expect(parse_bits("1.189731495357231765E4932", f80_format) == 0x7ffe_ffff_ffff_ffff_ffff);
    try #expect(parse_bits("1", f80_format) == 0x3fff_8000_0000_0000_0000);
    try #expect(parse_bits("1e5000", f128_format) == 0x7fff_0000_0000_0000_0000_0000_0000_0000);
    try #expect(parse_bits("1e-5000", f128_format) == 0);
    try #expect(parse_bits("0.1", f64_format) == 0x3fb999999999999a); // 和快路径一样
    try #expect(parse_bits("123.456e2", f64_format) == 0x40c81ccccccccccd);
    try #expect(parse_bits("0", f128_format) == 0 and parse_bits("0.000", f80_format) == 0);
}
