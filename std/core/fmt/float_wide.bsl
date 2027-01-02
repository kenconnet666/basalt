//*
f16 / bf16 / f80 / f128 的写法（fmt/index.bsl 的 write_float 用；f32 / f64 在 ryu.bsl，专门的版本更快）。
最短的、读回来一样的十进制：Ryu 的通用版（Ulf Adams 的 ryu/generic_128.c，Apache-2.0 或 Boost-1.0；照 Zig 的 lib/std/fmt/float.zig
的移植，MIT），128 位的尾数，表里存 5 的幂的高 249 位、每 56 个存一个，中间的乘一个小的 5 的幂插出来再按表修正；四种格式都走它。
定点小数（{v:.N}）和十进制解析的中点判断共用精确整数运算，按各自的输入范围分配栈上缓冲。
*//

// 一种二进制浮点的格式：存的尾数位数（f80 含显式存的整数位）、指数位数
pub const Format = struct { mantissa_bits: u32, exponent_bits: u32, explicit_leading_bit: bool = false };

pub const f16_format = Format{ .mantissa_bits = 10, .exponent_bits = 5 };
pub const bf16_format = Format{ .mantissa_bits = 7, .exponent_bits = 8 };
pub const f32_format = Format{ .mantissa_bits = 23, .exponent_bits = 8 };
pub const f64_format = Format{ .mantissa_bits = 52, .exponent_bits = 11 };
pub const f80_format = Format{ .mantissa_bits = 64, .exponent_bits = 15, .explicit_leading_bit = true };
pub const f128_format = Format{ .mantissa_bits = 112, .exponent_bits = 15 };

pub const Class = enum { zero, finite, inf, nan };

// digits × 10^exp
pub const Decimal = struct { digits: u128, exp: i32 };

const one: u128 = 1;

fn exponent_field(bits: u128, f: Format) u32 {
    return #trunc(u32, (bits >> (f.mantissa_bits as u7)) & ((one << (f.exponent_bits as u7)) - 1));
}

fn mantissa_field(bits: u128, f: Format) u128 {
    return bits & ((one << (f.mantissa_bits as u7)) - 1);
}

// 符号位
pub fn negative(bits: u128, f: Format) bool {
    return ((bits >> ((f.mantissa_bits + f.exponent_bits) as u7)) & 1) != 0;
}

pub fn classify(bits: u128, f: Format) Class {
    const e = exponent_field(bits, f);
    var m = mantissa_field(bits, f);
    if (f.explicit_leading_bit) m &= (one << ((f.mantissa_bits - 1) as u7)) - 1; // f80 的整数位不算
    if (e == (1 << (f.exponent_bits as u5)) - 1) return if (m == 0) .inf else .nan;
    if (e == 0 and mantissa_field(bits, f) == 0) return .zero;
    return .finite;
}

// ---------------------------------------------------------------- 最短的写法（Ryu 的通用版）

const pow5_inv_bitcount: i32 = 249;
const pow5_bitcount: i32 = 249;

// e == 0 时是 1，不然 ceil(log2(5^e))；e <= 2^15
fn pow5bits(e: u32) u32 {
    return #trunc(u32, (((e as u64) * 163391164108059) >> 46) + 1);
}

// floor(log10(2^e))；e <= 2^15
fn log10_pow2(e: u32) u32 {
    return #trunc(u32, ((e as u64) * 169464822037455) >> 49);
}

// floor(log10(5^e))；e <= 2^15
fn log10_pow5(e: u32) u32 {
    return #trunc(u32, ((e as u64) * 196742565691928) >> 48);
}

fn multiple_of_pow5(v: u128, p: u32) bool {
    var x = v;
    var count: u32 = 0;
    while (x > 0 and x % 5 == 0) {
        x /= 5;
        count += 1;
    }
    return count >= p;
}

fn multiple_of_pow2(v: u128, p: u32) bool {
    return (v & ((one << (p as u7)) - 1)) == 0;
}

// (a × b) >> shift，加上 corr，取低 256 位（Zig 的 mul_128_256_shift 拆成 64 位的格子算；这里直接用 384 位的整数）
fn mul_shift256(a: u128, b: u256, shift: u32, corr: u32) u256 {
    return #trunc(u256, ((a as u384) * (b as u384)) >> (shift as u9)) +% (corr as u256);
}

fn mul_shift128(m: u128, mul: u256, j: u32) u128 {
    return #trunc(u128, mul_shift256(m, mul, j, 0));
}

// 5^i 的高 249 位
fn compute_pow5(i: u32) u256 {
    const base = i / 56;
    const base2 = base * 56;
    const mul = pow5_split[base];
    if (i == base2) return mul;
    const delta = pow5bits(i) - pow5bits(base2);
    const corr = #trunc(u32, (pow5_errors[i / 32] >> ((2 * (i % 32)) as u6)) & 3);
    return mul_shift256(pow5_table[i - base2], mul, delta, corr);
}

// 1 / 5^i 的高 249 位
fn compute_inv_pow5(i: u32) u256 {
    const base = i.div_ceil(56);
    const base2 = base * 56;
    const mul = pow5_inv_split[base];
    if (i == base2) return mul + 1;
    const delta = pow5bits(base2) - pow5bits(i);
    const corr = #trunc(u32, (pow5_inv_errors[i / 32] >> ((2 * (i % 32)) as u6)) & 3) + 1;
    return mul_shift256(pow5_table[base2 - i], mul, delta, corr);
}

// 有限、不是 0 的值的最短十进制写法（符号不管）：读回来还是它、位数最少，一样少时取离原值最近的。
// 和 generic_128.c 不同的一处（自己定的，照 d2s.c / f2s.c）：vr 是不是精确的（去掉的数字全是 0）要 5^q（e2 >= 0）/ 2^q（e2 < 0）
// 整除 mv，generic_128.c 写成 q - 1，太松：恰好在一半上的判断错了（bf16 的 962560 写成 962000，963000 更近）；
// 改了以后 f16 / bf16 的每个值、f80 / f128 的几千个随机值都和精确算的（分数）一样
pub fn shortest(bits: u128, f: Format) Decimal {
    const mb = f.mantissa_bits;
    const bias: i32 = (1 << ((f.exponent_bits - 1) as u5)) - 1;
    const ieee_mantissa = mantissa_field(bits, f);
    const ieee_exponent = exponent_field(bits, f);
    var e2: i32 = 0; // 多减 2 给区间的边界留两位
    var m2: u128 = 0;
    if (f.explicit_leading_bit) {
        e2 = ((if (ieee_exponent == 0) 1 else ieee_exponent) as i32) - bias - (mb as i32) + 1 - 2;
        m2 = ieee_mantissa;
    } else if (ieee_exponent == 0) {
        e2 = 1 - bias - (mb as i32) - 2;
        m2 = ieee_mantissa;
    } else {
        e2 = (ieee_exponent as i32) - bias - (mb as i32) - 2;
        m2 = (one << (mb as u7)) | ieee_mantissa;
    }
    const accept_bounds = (m2 & 1) == 0;
    // 能读回来的区间 [mm, mp]（都乘了 4）；尾数是 2 的幂时下边界离得近一半
    const mv = 4 * m2;
    const pow2_mantissa: u128 = if (f.explicit_leading_bit) one << ((mb - 1) as u7) else 0;
    const mm_shift: u128 = if (ieee_mantissa != pow2_mantissa or ieee_exponent == 0) 1 else 0;
    var vr: u128 = 0;
    var vp: u128 = 0;
    var vm: u128 = 0;
    var e10: i32 = 0;
    var vm_zeros = false; // 去掉的数字全是 0
    var vr_zeros = false;
    if (e2 >= 0) {
        const q = log10_pow2(e2 as u32) - (if (e2 > 3) 1 else 0);
        e10 = q as i32;
        const i = (-e2 + (q as i32) + pow5_inv_bitcount + (pow5bits(q) as i32) - 1) as u32;
        const pow5 = compute_inv_pow5(q);
        vr = mul_shift128(4 * m2, pow5, i);
        vp = mul_shift128(4 * m2 + 2, pow5, i);
        vm = mul_shift128(4 * m2 - 1 - mm_shift, pow5, i);
        if (q <= 55) { // mp、mv、mm 里最多一个是 5 的倍数
            if (mv % 5 == 0) { // generic_128.c（和 Zig 照它的移植）这里写的是 q - 1，见 shortest 上面的说明
                vr_zeros = multiple_of_pow5(mv, q);
            } else if (accept_bounds) {
                vm_zeros = multiple_of_pow5(mv - 1 - mm_shift, q);
            } else if (multiple_of_pow5(mv + 2, q)) {
                vp -= 1;
            }
        }
    } else {
        const q = log10_pow5((-e2) as u32) - (if (-e2 > 1) 1 else 0);
        e10 = (q as i32) + e2;
        const i = -e2 - (q as i32);
        const j = ((q as i32) - ((pow5bits(i as u32) as i32) - pow5_bitcount)) as u32;
        const pow5 = compute_pow5(i as u32);
        vr = mul_shift128(4 * m2, pow5, j);
        vp = mul_shift128(4 * m2 + 2, pow5, j);
        vm = mul_shift128(4 * m2 - 1 - mm_shift, pow5, j);
        if (q <= 1) { // mv = 4 × m2 至少有两个 0 位；mm 只在 mm_shift 是 1 时有一个
            vr_zeros = true;
            if (accept_bounds) {
                vm_zeros = mm_shift == 1;
            } else {
                vp -= 1;
            }
        } else if (q < 127) {
            vr_zeros = multiple_of_pow2(mv, q); // 同上：generic_128.c 写的是 q - 1
        }
    }
    // 在区间里找最短的：一位位去掉，直到上下界的前缀一样
    var removed: i32 = 0;
    var last: u128 = 0;
    while (vp / 10 > vm / 10) {
        vm_zeros = vm_zeros and vm % 10 == 0;
        vr_zeros = vr_zeros and last == 0;
        last = vr % 10;
        vr /= 10;
        vp /= 10;
        vm /= 10;
        removed += 1;
    }
    if (vm_zeros) {
        while (vm % 10 == 0) {
            vr_zeros = vr_zeros and last == 0;
            last = vr % 10;
            vr /= 10;
            vp /= 10;
            vm /= 10;
            removed += 1;
        }
    }
    if (vr_zeros and last == 5 and vr % 2 == 0) last = 4; // 恰好 .5000…：舍入到偶数
    const up = (vr == vm and (!accept_bounds or !vm_zeros)) or last >= 5;
    return .{ .digits = vr + (if (up) 1 else 0), .exp = e10 + removed };
}

// ---------------------------------------------------------------- 定点小数（精确）

// 定点写法最长：f128 最大的值有 4933 位整数，加小数点和至多 300 位小数
pub const fixed_len = 5300;

// 不是负的大整数：低位在前的 32 位格子
const Big = struct {
    d: []u32,
    n: usize = 0, // 用到的格子（最高的那个不是 0）

    fn set(self: *Big, v: u128) void {
        self.n = 0;
        var x = v;
        while (x != 0) {
            self.d[self.n] = #trunc(u32, x);
            self.n += 1;
            x >>= 32;
        }
    }

    fn mul_small(self: *Big, k: u32) void {
        var carry: u64 = 0;
        for i in [0..self.n) {
            const p = (self.d[i] as u64) * k + carry;
            self.d[i] = #trunc(u32, p);
            carry = p >> 32;
        }
        if (carry != 0) {
            self.d[self.n] = #trunc(u32, carry);
            self.n += 1;
        }
    }

    // 除以 k，返回余数
    fn div_small(self: *Big, k: u32) u32 {
        var rem: u64 = 0;
        var i = self.n;
        while (i > 0) {
            i -= 1;
            const cur = (rem << 32) | self.d[i];
            self.d[i] = #trunc(u32, cur / k);
            rem = cur % k;
        }
        while (self.n > 0 and self.d[self.n - 1] == 0) self.n -= 1;
        return #trunc(u32, rem);
    }

    fn add_one(self: *Big) void {
        var i: usize = 0;
        while (i < self.n) {
            self.d[i] +%= 1;
            if (self.d[i] != 0) return;
            i += 1;
        }
        self.d[self.n] = 1;
        self.n += 1;
    }

    fn bit(self: *const Big, i: u64) bool {
        const w = (i / 32) as usize; // 位位置是 u64，字的下标是 usize
        if (w >= self.n) return false;
        return ((self.d[w] >> ((i % 32) as u5)) & 1) != 0;
    }

    // 第 i 位以下（不含）有没有 1
    fn any_below(self: *const Big, i: u64) bool {
        const w = (i / 32) as usize; // 位位置是 u64，字的下标是 usize
        for k in [0..#min(w, self.n)) {
            if (self.d[k] != 0) return true;
        }
        if (w < self.n and (i % 32) != 0 and (self.d[w] & ((1 << ((i % 32) as u5)) - 1)) != 0) return true;
        return false;
    }

    fn shl(self: *Big, s: u64) void {
        if (self.n == 0 or s == 0) return;
        const words = (s / 32) as usize;
        const bits: u5 = (s % 32) as u5;
        var top = self.n + words;
        self.d[top] = 0;
        var i = self.n;
        while (i > 0) {
            i -= 1;
            const v = self.d[i];
            if (bits != 0) self.d[i + words + 1] |= v >> ((32 - (bits as u32)) as u5);
            self.d[i + words] = if (bits != 0) v << bits else v;
        }
        for k in [0..words) { self.d[k] = 0; }
        top += 1;
        while (top > 0 and self.d[top - 1] == 0) top -= 1;
        self.n = top;
    }

    // 右移 s 位，就近、一样近取偶
    fn shr_round(self: *Big, s: u64) void {
        if (s == 0 or self.n == 0) return;
        const half = self.bit(s - 1);
        const sticky = self.any_below(s - 1);
        const words = (s / 32) as usize;
        if (words >= self.n) {
            self.n = 0;
        } else {
            const bits: u5 = (s % 32) as u5;
            const left = self.n - words;
            for k in [0..left) {
                var v = self.d[k + words];
                if (bits != 0) {
                    v >>= bits;
                    if (k + words + 1 < self.n) v |= self.d[k + words + 1] << ((32 - (bits as u32)) as u5);
                }
                self.d[k] = v;
            }
            self.n = left;
            while (self.n > 0 and self.d[self.n - 1] == 0) self.n -= 1;
        }
        if (half and (sticky or self.bit(0))) self.add_one();
    }

    // 5^13 是能放进 u32 的最大整次幂。乘 10^n 的 2^n 部分合并到移位里。
    fn mul_pow5(self: *Big, n: u32) void {
        var left = n;
        while (left >= 13) {
            self.mul_small(1_220_703_125);
            left -= 13;
        }
        if (left == 0) return;
        var k: u32 = 1;
        for _ in [0..left) { k *= 5; }
        self.mul_small(k);
    }

    // 会消耗整数，返回第一位的下标。
    fn digits(self: *Big, out: []u8, min_digits: usize) usize {
        // 十进制从后往前写进 out 的末尾，至少 min_digits 位
        var at: usize = out.len;
        var count: usize = 0;
        while (self.n > 0) {
            var chunk = self.div_small(1_000_000_000);
            const last = self.n == 0;
            var k: u32 = 0;
            while (k < 9 and (!last or chunk != 0)) {
                at -= 1;
                out[at] = '0' + #trunc(u8, chunk % 10);
                chunk /= 10;
                count += 1;
                k += 1;
            }
        }
        while (count < min_digits) {
            at -= 1;
            out[at] = '0';
            count += 1;
        }
        return at;
    }
};

// 有限的值（符号不管）写成定点小数，小数点后 precision 位，按精确的值舍入（就近、一样近取偶）
pub fn fixed(out: *[fixed_len]u8, bits: u128, f: Format, precision: u32) []u8 {
    var words: [560]u32 = undefined; // 2^16384 × 10^300 以内
    return fixed_into(out, &words, bits, f, precision);
}

// f64 最多 309 位整数。只按 f64 的上限留栈空间，f32 / f16 / bf16 扩到 f64 时没有舍入。
pub const fixed64_len = 309 + 1 + 300;

pub fn fixed64(out: *[fixed64_len]u8, bits: u64, precision: u32) []u8 {
    if (fixed_short(out, bits, precision)) |s| return s;
    return fixed64_long(out, bits, precision);
}

// 平常的数走这条（2026 年的账：大整数那条 200 纳秒，这条 60）：v = m × 2^-s，m × 10^precision 不到 117 位，放得进 u128——一次乘、
// 一次移位就是精确的商和余数，舍入也精确。小数位多过 19、乘完放不进 u64 的、2^52 以上的整数给 null
fn fixed_short(out: []u8, bits: u64, precision: u32) ?[]u8 {
    const ef = #trunc(u32, bits >> 52) & 0x7ff;
    if (precision >= tens.len or ef >= 1075) return null;
    const m = (bits & 0xfffffffffffff) | (if (ef != 0) (1 as u64) << 52 else 0);
    const s = 1075 - #max(ef, 1);
    var n: u64 = 0;
    if (s < 120) { // 不然连一半都不到：是 0
        const x = m as u128 * tens[precision as usize];
        const half = one << ((s - 1) as u7);
        const rest = x & ((half << 1) - 1);
        var q = x >> (s as u7);
        if (rest > half or rest == half and q & 1 == 1) q += 1;
        if (q >> 64 != 0) return null;
        n = #trunc(u64, q);
    }
    var at = out.len;
    for _ in [0..precision) {
        at -= 1;
        out[at] = '0' + #trunc(u8, n % 10);
        n /= 10;
    }
    if (precision > 0) { at -= 1; out[at] = '.'; }
    while (true) {
        at -= 1;
        out[at] = '0' + #trunc(u8, n % 10);
        n /= 10;
        if (n == 0) return out[at..];
    }
}

const tens = [_]u64{
    1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000, 10_000_000_000,
    100_000_000_000, 1_000_000_000_000, 10_000_000_000_000, 100_000_000_000_000, 1_000_000_000_000_000,
    10_000_000_000_000_000, 100_000_000_000_000_000, 1_000_000_000_000_000_000, 10_000_000_000_000_000_000
};

fn fixed64_long(out: *[fixed64_len]u8, bits: u64, precision: u32) []u8 {
    var words: [65]u32 = undefined; // 2^1024 × 10^300 以内，左移临时多用一格
    return fixed_into(out, &words, bits, f64_format, precision);
}

// 有限的值（符号不管）= m × 2^e
fn taken_apart(bits: u128, f: Format) struct { m: u128, e: i32 } {
    const bias: i32 = (1 << ((f.exponent_bits - 1) as u5)) - 1;
    const mb = f.mantissa_bits as i32;
    const ef = exponent_field(bits, f);
    const m = mantissa_field(bits, f);
    if (f.explicit_leading_bit) return .{ .m, .e = ((if (ef == 0) 1 else ef) as i32) - bias - (mb - 1) };
    if (ef == 0) return .{ .m, .e = 1 - bias - mb };
    return .{ .m = m | one << (f.mantissa_bits as u7), .e = (ef as i32) - bias - mb };
}

fn fixed_into(out: []u8, words: []u32, bits: u128, f: Format, precision: u32) []u8 {
    var .{ .m, .e } = taken_apart(bits, f);
    // m × 2^e × 10^precision，只在最后一步右移时舍入。
    var x = Big{ .d = words };
    x.set(m);
    x.mul_pow5(precision);
    e += precision as i32;
    if (e >= 0) x.shl(e as u64) else x.shr_round((-e) as u64);
    const at = x.digits(out, (precision as usize) + 1);
    const count = out.len - at;
    if (precision == 0) return out[at..];
    // 小数点插在倒数第 precision 位前：前面的整数部分往前挪一格
    const int_len = count - precision;
    for k in [0..int_len) { out[at - 1 + k] = out[at + k]; }
    out[at - 1 + int_len] = '.';
    return out[at - 1 ..];
}

// m × 2^e 的十进制有效数字，十进制指数为 min(e, 0)
fn exact_digits(buf: []u8, words: []u32, m: u128, e: i32) []u8 {
    var x = Big{ .d = words };
    x.set(m);
    if (e < 0) x.mul_pow5((-e) as u32) else x.shl(e as u64);
    const start = x.digits(buf, 1);
    return buf[start..];
}

/// 有限、不是 0 的值（符号不管）的头 out.len 位有效数字，按精确的值舍入一次（就近、一样近取偶）；给第一位的次数：d.ddd × 10^次数
pub fn leading(out: []u8, bits: u128, f: Format) i32 {
    var buf: [11_600]u8 = undefined; // f128 最小的值展开有 11563 位
    var words: [1_210]u32 = undefined;
    return leading_into(out, &buf, &words, bits, f);
}

// f64 展开最多 768 位，只按它留栈空间
pub fn leading64(out: []u8, bits: u64) i32 {
    var buf: [768]u8 = undefined;
    var words: [80]u32 = undefined;
    return leading_into(out, &buf, &words, bits, f64_format);
}

fn leading_into(out: []u8, buf: []u8, words: []u32, bits: u128, f: Format) i32 {
    const v = taken_apart(bits, f);
    const ds = exact_digits(buf, words, v.m, v.e);
    const power = #min(v.e, 0) + (ds.len as i32) - 1;
    const keep = #min(ds.len, out.len);
    for *o, c in out[0..keep], ds[0..keep] { o.* = c; }
    out[keep..].fill('0');
    if (ds.len == keep) return power;
    const rest = ds[keep + 1 ..];
    if (ds[keep] < '5' or ds[keep] == '5' and rest.all(|c| => c == '0') and (out[keep - 1] - '0') % 2 == 0)
        return power;
    var k = keep;
    while (k > 0) : (out[k] = '0') {
        k -= 1;
        if (out[k] != '9') {
            out[k] += 1;
            return power;
        }
    }
    out[0] = '1'; // 999…：进到下一位
    return power + 1;
}

// 断言对照两边的值时显示 17 位有效数字（原来的 %.17g）。按精确值一次舍入，
// 不能从最短的十进制表示补零：0.1 的二进制值在 17 位时要显示成 0.10000000000000001。
pub fn significant17(raw: u64) Decimal {
    if (raw << 1 == 0) return .{ .digits = 0, .exp = 0 };
    var ds: [17]u8 = undefined;
    var exp = leading64(&ds, raw & 0x7fff_ffff_ffff_ffff) - 16;
    var v: u64 = 0;
    for c in ds { v = v * 10 + (c - '0'); }
    while (v % 10 == 0) {
        v /= 10;
        exp += 1;
    }
    return .{ .digits = v, .exp };
}

// 解析的两个候选相邻时，和正中间的 m × 2^e 精确比较。s 已通过语法检查，point 为去掉前导零后的小数点位置。
// f64 最小的中点为 2^-1075，m 不到 2^54，所以 m × 5^1075 最多 2551 位二进制、768 位十进制。
// 只展开中点，不复制输入。即使两者前几千位都相等，后面有一个非零也能区分。
pub fn above_midpoint(s: []const u8, point: i64, m: u64, e: i32, lower_odd: bool) bool {
    var buf: [768]u8 = undefined;
    var words: [80]u32 = undefined;
    const digits = exact_digits(&buf, &words, m, e);
    const mid_point = (digits.len as i64) + #min(e, 0);
    if (point != mid_point) return point > mid_point;
    var i: usize = 0;
    for c in s {
        if (c == 'e' or c == 'E') break;
        if (c == '.' or c == '+' or c == '-' or (i == 0 and c == '0')) continue;
        const digit: u8 = if (i < digits.len) digits[i] else '0';
        if (c != digit) return c > digit;
        i += 1;
    }
    while (i < digits.len) : (i += 1) {
        if (digits[i] != '0') return false;
    }
    return lower_odd; // 恰好一半，取偶数
}

// ---------------------------------------------------------------- 表（Ryu 的 generic_128 算出来的，照 Zig 的 float.zig 拷过来）

// 5^i（i < 56）
const pow5_table = [56]u128{
    0x00000000000000000000000000000001,
    0x00000000000000000000000000000005,
    0x00000000000000000000000000000019,
    0x0000000000000000000000000000007d,
    0x00000000000000000000000000000271,
    0x00000000000000000000000000000c35,
    0x00000000000000000000000000003d09,
    0x0000000000000000000000000001312d,
    0x0000000000000000000000000005f5e1,
    0x000000000000000000000000001dcd65,
    0x000000000000000000000000009502f9,
    0x00000000000000000000000002e90edd,
    0x0000000000000000000000000e8d4a51,
    0x00000000000000000000000048c27395,
    0x0000000000000000000000016bcc41e9,
    0x0000000000000000000000071afd498d,
    0x00000000000000000000002386f26fc1,
    0x0000000000000000000000b1a2bc2ec5,
    0x0000000000000000000003782dace9d9,
    0x000000000000000000001158e460913d,
    0x0000000000000000000056bc75e2d631,
    0x00000000000000000001b1ae4d6e2ef5,
    0x0000000000000000000878678326eac9,
    0x0000000000000000002a5a058fc295ed,
    0x000000000000000000d3c21bcecceda1,
    0x00000000000000000422ca8b0a00a425,
    0x000000000000000014adf4b7320334b9,
    0x00000000000000006765c793fa10079d,
    0x000000000000000204fce5e3e2502611,
    0x000000000000000a18f07d736b90be55,
    0x00000000000000327cb2734119d3b7a9,
    0x00000000000000fc6f7c40458122964d,
    0x00000000000004ee2d6d415b85acef81,
    0x00000000000018a6e32246c99c60ad85,
    0x0000000000007b426fab61f00de36399,
    0x000000000002684c2e58e9b04570f1fd,
    0x00000000000c097ce7bc90715b34b9f1,
    0x00000000003c2f7086aed236c807a1b5,
    0x00000000012ced32a16a1b11e8262889,
    0x0000000005e0a1fd2712875988becaad,
    0x000000001d6329f1c35ca4bfabb9f561,
    0x0000000092efd1b8d0cf37be5aa1cae5,
    0x00000002deaf189c140c16b7c528f679,
    0x0000000e596b7b0c643c7196d9ccd05d,
    0x00000047bf19673df52e37f2410011d1,
    0x00000166bb7f0435c9e717bb45005915,
    0x00000701a97b150cf18376a85901bd69,
    0x000023084f676940b7915149bd08b30d,
    0x0000af298d050e4395d69670b12b7f41,
    0x00036bcfc1194751ed30f03375d97c45,
    0x00111b0ec57e6499a1f4b1014d3f6d59,
    0x00558749db77f70029c77506823d22bd,
    0x01aba4714957d300d0e549208b31adb1,
    0x085a36366eb71f04147a6da2b7f86475,
    0x29c30f1029939b146664242d97d9f649,
    0xd0cf4b50cfe20765fff4b4e3f741cf6d,
};

// 5^(56·i) 的高 249 位左右（同 Ryu 的 generic_128）
const pow5_split = [89]u256{
    0x0100000000000000000000000000000000000000000000000000000000000000,
    0x0105031e2503da893f7ff1e21cf5124348400000000000000000000000000000,
    0x010a1f5b813246653c07c59ed78c09bb60e94fde0330f2212ea2eebee3d257e5,
    0x010f5535fef208450d21f689a5e0ba1085f6231f93842f43a5640967b2d0deab,
    0x0114a52dffc679925f057ad6e1b33554df78218b8b9b52f91baf2497ff066293,
    0x011a0fc668aac6fd65b61690f6c847c3d0fd8c6e61ea01680d4cfa0e5a78ff42,
    0x011f9584aeab1dc9cc42749e154bd14f632920c7b148de181ca8de546bb86cfc,
    0x012536f0e3bcfe45723860deba3616bfbe405b12a22d552d7ca0c234c4381dc7,
    0x012af495c3d7efe7a74fd53910719d286e7823b0861ab89005ff4ce7144fb9ef,
    0x0130cf00c24fd9c9e97e3a9395999abcd050974c01dd3ec606b7e6d81e817bd3,
    0x0136c6c21772487c8ccaa9298b92baefe4e7e4dd705ed700cd4dd26f069da25c,
    0x013cdc6cce67f0aac205c010727fac16ab1f0d0d11f1d6f3d619a96ecc15b8d2,
    0x01431096d35bc492c8abc09b749677a9bb0982143a45eb5b8a7df7300fb0da78,
    0x014963d901e8f9095a896444e83d63d77e3f8046e188a34eabe0ca112803be67,
    0x014fd6cf33d15d933239e94b877813f4deeb2667019d6a09194c5a1b506df9cf,
    0x01566a184ffd7215987894aea2a36529b90058810a0d1a5baaf4801bf041e12d,
    0x015d1e5659c7abb7d30e151b0e473b1e6a825fd3ce55fa6abde916a26ebbe0dd,
    0x0163f42e809461cbd1bb253e1387dfeb59ca7fa7f96b69be4b103106a4326024,
    0x016aec492fb7e2f53c32636b0752863afc6fdb05fd38ebf99e4e19b3e2691d66,
    0x017207521eac3a4bc5c61b607c1f1ba50cd4ecd37bf8ded33912336034b67b3d,
    0x017945f8619833e1213d6b9632c8ea118affc81bdfc2fcabebe08c2a4d684035,
    0x0180a8ee7a2937e4d6497a98000855a24a1b763882dd7ccc3facf7e6a8452f17,
    0x018830ea68c19b9952fd461b7afd48f3c6dd58610b2879981fba126325deaa11,
    0x018fdea5bdfd0f6ea2ec9e99f22d69bd9cbabab52a33c69485fc9fe41b6da4bb,
    0x0197b2ddac8cd9e1037d6ff7b8397d166ee486a50d75e1d09db15bf65c009298,
    0x019fae531b6d972ce5b9c8e58c33547ec618d721710e9aa313c0f83c8709eb29,
    0x01a7d1cab8783e87a1c8fbdf829480dc9fd51a2d7b2a89c91cbbb2058d1f4891,
    0x01b01e0d0b503655036e2af8c144940ad3d5cd85086ea5586a2447af26af7db9,
    0x01b893e688b049c6c1f61731ed7789e197998a5846dbd9aef19fee5ac978f3c8,
    0x01c13427a6185b74c58d8d82ec9c08fc2abc57bbafa2553c846e63eed720bbff,
    0x01c9ffa4edddb9ccb10fd1b9f813b78675783476e4d6f1328fd6b1b1de55b4f8,
    0x01d2f73713a003b5676346c8551b479e9f51e128817d2f7fcc4934b80db8babb,
    0x01dc1bbb09249571185a80e1e6764356f7840af1f470a291177e69fef2c60519,
    0x01e56e12139a7fa6b9457e18c75029c09dad233c082253434e005a0a2262e6c3,
    0x01eeef21e149148b9c11e2732b9f384e8fcf41511303a341f23f50fe5159e3b9,
    0x01f89fd49fab216814f46f327d642889f590a3767f35d6242236dff15f7cb136,
    0x0101408c88fc7a93e36f635b539bd7509b767f093152e5e31dde4749978073e1,
    0x010649f15411afa822198d0cd8bad36597e463e96f32d6e4f059889e56c056c4,
    0x010b6c94cb20eecc1cffc568611b97e3471535f9b79281cdf304592ec5347498,
    0x0110a8f5763b1cb7b23ae7de7d558792c83e230a5441da678becd9f9e85a912d,
    0x0115ff9457a3f10a923c6852363deacd8e637c29040299b5e0c61275a1955b60,
    0x011b70f4f83cadb0e73d2707ae7a90d103424d865fe91057d156a1ed2090e71d,
    0x0120fd9d742d129367398bdca32c5802348f41c2bbf8f30d71cafccb2865614e,
    0x0126a61687cbc5825282680f9fdd592e87a39776fa00b4eda714dff2a0b33f15,
    0x012c6aeb9cc76c665afdf4fa53889c236ead4620c44f70ee0da9cd6dd08eaa19,
    0x01324caad791bdfc86b50910b2c8ba38df6d3e034c83b45485b06b9216130844,
    0x01384be5250dd3bb6ca3dbd512f668c03e0f29fabcb4a3585f3615ce78409d9a,
    0x013e692e48830df9496a0011b24a53d23e656e20a44744e6ca6260909f614c3b,
    0x0144a51ce9d5e203f9e13cf017990471b2bd32fd3e8baf12fb19a06caa7e7143,
    0x014b004aa407f0968e74b0510d2e0342cb41d5e7ec5b82eef9c3f16876116ba1,
    0x01517b541400c9f489164634e1d6a8899caf0de724fd62b7aa78fec5c62a9f4e,
    0x015816d8e7a0cbf199f437bc3e8e6aad49087fbba218e00d703d78494339ae14,
    0x015ed37bed1f8d4e80ee61c00843b49aaa01b6fb233626d8d08d6d55c699fa4d,
    0x0165b1e322b751194aff2b396e04653a28c381dbaad77967d0389db9707f8989,
    0x016cb2b7c69f042926818740e2441eaacf398762ad36264b488519081a48e705,
    0x0173d6a667544e5d3623891a057064d7a77dfe24501ab42ced7d705ce68f0fd8,
    0x017b1e5ef43748fadaacceca8c37a5ec3769297992daa7c938604693c25e8b8e,
    0x01828a94ce7973639d7112031c9edd34a4862711d8d158f44cae09d7ebe2d28d,
    0x018a1bfeda61875df9f0a667529090cb3e265a063f83a3fd80b4608622cd5f36,
    0x0191d35790e5d657823435d5cf9f153a7bf110931480440caeeae7a967ffc974,
    0x0199b15d119ee15b0825c53e13b20c2c13939f33006b522cc96bd5dee882a23d,
    0x01a1b6d13513e5f363beec028af944166b18a7cf7dd948af1ee75da9e3211e9a,
    0x01a9e4799f6322dbeb97b9a05e4798ed209293a1284970ec4cb5b7aaad2dc39b,
    0x01b23b1fd347a0339888513ba436b13af53701559036a0ec547ea0199e9d406b,
    0x01babb91457e4fe7ef2b54231d83a1062f1213c8494225479a26994cf4cf3709,
    0x01c3669f708c643a08e589a595ae7614f6028688cc142eb86dd13c79ee67b3fe,
    0x01cc3d1fe8e8c39b53c41511e2269f20da16222c14ddb6beaed181458d805b5d,
    0x01d53fec718a8aa9c38f923ab8683da73b542759743caa23ea8ff4a920ce82ac,
    0x01de6fe310de96cd21ecb3dbc42b348bd957c6692d5fec53686ca8c1db224e38,
    0x01e7cde626261de1def1b28d7572a9705e6a1d22bee0ab6371c997e9598ff746,
    0x01f15adc7f40617a2b93628e9b1f1384d3e9a9a64046f3053dcd25599bf4b7b0,
    0x01fb17b16ee1968d3cd63a4e8a681cf629d0f1db6ce0e584dbd940031d4771a3,
    0x010282aa719c9277abe45ca05f9ba9794402a3b9af4a6911879cbfd9293570f9,
    0x0107925dbe84b6525af82e6bf877027919cea5ea785f1f4d82bc2e63f7ff1806,
    0x010cbb6f5399a5073c06cea0151d342f1fbe1fa4005fed67476aa4205d507e8f,
    0x0111fe5e575bce8a639358a08ebc4a5274e364add9b2a88698eca0f75fc01d90,
    0x01175bac6d9891668210f365cbeddd1639586ede5168bcb598bc40eb7451346c,
    0x011cd3ddc3e47e57ca5e678ca57a25f56f6fef0da29ab02e7b570fb0bcc623d0,
    0x012267791e54261fcb5ad4c61151d16aae6bb8483033bce304ffdb36d1aee4ab,
    0x01281707e474ab08553b7548cbdfc28341ca827b28282854aae515ce5133a97a,
    0x012de3162e8555aea311193565f8b6686e30dde587359682061eee8028a48df7,
    0x0133cc32d2f372f1e374010c8ce3a20a7f7ecdacd9869e032fb1761f7443078d,
    0x0139d2ef7419c7417ac3ab3a80555c9fd4df55865ab3983ebb36e3da59d6f21c,
    0x013ff7e08e44ea0893007839b0c8066f0232905f41588acd394154dabcc73239,
    0x01463b9d85fde2966145142a2e4b4abc2120154785e05593a92b53293c09717f,
    0x014c9ec0b69c66a59ab708a55e4605fc277b1d9f247a477d80759f292db5bc19,
    0x015321e78122218a890570995790517f27bdc2c55142490aa0c40884ba56b1d0,
    0x0159c5b25b607216b31a53baa245c84f1acdf443099dc170c212344cb1c0c73e,
    0x01608ac4df6a146bceb1f1fbc058074d8dbda2f384db3570510159b4226648eb,
};

// pow5_split 插出来的值的修正（每个 2 位）
const pow5_errors = [156]u64{
    0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x9555596400000000,
    0x65a6569525565555, 0x4415551445449655, 0x5105015504144541, 0x65a69969a6965964,
    0x5054955969959656, 0x5105154515554145, 0x4055511051591555, 0x5500514455550115,
    0x0041140014145515, 0x1005440545511051, 0x0014405450411004, 0x0414440010500000,
    0x0044000440010040, 0x5551155000004001, 0x4554555454544114, 0x5150045544005441,
    0x0001111400054501, 0x6550955555554554, 0x1504159645559559, 0x4105055141454545,
    0x1411541410405454, 0x0415555044545555, 0x0014154115405550, 0x1540055040411445,
    0x0000000500000000, 0x5644000000000000, 0x1155555591596555, 0x0410440054569565,
    0x5145100010010005, 0x0555041405500150, 0x4141450455140450, 0x0000000144000140,
    0x5114004001105410, 0x4444100404005504, 0x0414014410001015, 0x5145055155555015,
    0x0141041444445540, 0x0000100451541414, 0x4105041104155550, 0x0500501150451145,
    0x1001050000004114, 0x5551504400141045, 0x5110545410151454, 0x0100001400004040,
    0x5040010111040000, 0x0140000150541100, 0x4400140400104110, 0x5011014405545004,
    0x0000000044155440, 0x0000000010000000, 0x1100401444440001, 0x0040401010055111,
    0x5155155551405454, 0x0444440015514411, 0x0054505054014101, 0x0451015441115511,
    0x1541411401140551, 0x4155104514445110, 0x4141145450145515, 0x5451445055155050,
    0x4400515554110054, 0x5111145104501151, 0x565a655455500501, 0x5565555555525955,
    0x0550511500405695, 0x4415504051054544, 0x6555595965555554, 0x0100915915555655,
    0x5540001510001001, 0x5450051414000544, 0x1405010555555551, 0x5555515555644155,
    0x5555055595496555, 0x5451045004415000, 0x5450510144040144, 0x5554155555556455,
    0x5051555495415555, 0x5555554555555545, 0x0000000010005455, 0x4000005000040000,
    0x5565555555555954, 0x5554559555555505, 0x9645545495552555, 0x4000400055955564,
    0x0040000000000001, 0x4004100100000000, 0x5540040440000411, 0x4565555955545644,
    0x1140659549651556, 0x0100000410010000, 0x5555515400004001, 0x5955545555155255,
    0x5151055545505556, 0x5051454510554515, 0x0501500050415554, 0x5044154005441005,
    0x1455445450550455, 0x0010144055144545, 0x0000401100000004, 0x1050145050000010,
    0x0415004554011540, 0x1000510100151150, 0x0100040400001144, 0x0000000000000000,
    0x0550004400000100, 0x0151145041451151, 0x0000400400005450, 0x0000100044010004,
    0x0100054100050040, 0x0504400005410010, 0x4011410445500105, 0x0000404000144411,
    0x0101504404500000, 0x0000005044400400, 0x0000000014000100, 0x0404440414000000,
    0x5554100410000140, 0x4555455544505555, 0x5454105055455455, 0x0115454155454015,
    0x4404110000045100, 0x4400001100101501, 0x6596955956966a94, 0x0040655955665965,
    0x5554144400100155, 0xa549495401011041, 0x5596555565955555, 0x5569965959549555,
    0x969565a655555456, 0x0000001000000000, 0x0000000040000140, 0x0000040100000000,
    0x1415454400000000, 0x5410415411454114, 0x0400040104000154, 0x0504045000000411,
    0x0000001000000010, 0x5554000000001040, 0x5549155551556595, 0x1455541055515555,
    0x0510555454554541, 0x9555555555540455, 0x6455456555556465, 0x4524565555654514,
    0x5554655255559545, 0x9555455441155556, 0x0000000051515555, 0x0010005040000550,
    0x5044044040000000, 0x1045040440010500, 0x0000400000040000, 0x0000000000000000,
};

// 1 / 5^(56·i) 的高位
const pow5_inv_split = [89]u256{
    0x0200000000000000000000000000000000000000000000000000000000000000,
    0x01f62b0b257c0d1a5dddadc5e1e1aace25585c9e2c59f5a815d778eb40769ac1,
    0x01ec866b79e0cba6fa9a8c2f6bfe942dab5412a03ab2a94ab3dc337f4d28ff1c,
    0x01e3113363787f1943b889cd87964f3583f01e6c2e8e619469b1030355a33ae8,
    0x01d9ca79d894629d7b49f17eac6a48c8508c1358b8f133946d37b7f8424c1ba3,
    0x01d0b15a491eb84593a366801f1f39fed1f221f3ec90465e28d480c11fc21bcf,
    0x01c7c4f4889b1b316ffa363646102d364a6c763e58ad1b87c4e899d3337fda42,
    0x01bf046cb892f6a8a79650b9d65fda081b17eefa978b366b63afd78c374ef53c,
    0x01b66eeb336c0e8489098cc79dcd70dcf84e4d89150a713f4eb914bb8cbae8b4,
    0x01ae039c77a70f7e8f8ca9a0e4e3cd873f422c81345fbe3d3da7408f33c88e75,
    0x01a5c1b1138427fac1c0175b1bf81b191ce5b67782b618e029b5e5bd807d8186,
    0x019da85d910bb3b77d50abc24e227910f780566055125703b88fbef1573d2512,
    0x0195b6da62790e6df85fffe251350098b584dff71d02a64e4b2582f5965a11ab,
    0x018dec63cf05aae12d60ac1848df21d3d00d39f1ea3a5cbccac04791f42faf62,
    0x01864839e012951ce11cb45ca22d75e322dac1a05d58c613dd98eeb9196dbc3b,
    0x017ec9a04eae8fbce124ac4981afb2662e3f6c0d3f164df080a346947cce8909,
    0x01776fde717704fe5ada954b6a176bb81a01bce7b3ab7cd2e84edc7e1ecfe0aa,
    0x01703a3f2ad20d1b1c49a4ad8a814a0612dc679b9b486ce4ed89cb45f0c98807,
    0x01692810d77fd4018769c97cb6c8abdf2c6e73e2b60d5878edee442e8364439e,
    0x016238a53d81b0e4d18de0eb89703f8e5ada505fc36e2250f3fa6939e01743c1,
    0x015b6b517b554a60a2c26c6d0d2c3483ca50c563ec3ac9bb86fb6367f1c201d6,
    0x0154bf6df7822a02170a1618b2ed64204f504be65791ed6101de2c7be5f52dd3,
    0x014e3456507829f74d0019f570189c5d62decb076b66daa84c8c7695697a8f1e,
    0x0147c9694cbd2f6ed5f5a57c2cf2ecbe4ed7e7dd4decc34655e1a019d93b5ee8,
    0x01417e08cb68abd242dc3efe2c85d755905045c71f5ee964dcc7bbf6d1f2e361,
    0x013b5199b4eb66836b4b8b1abf2348edafe6da35aef3721c139c428806a8bfad,
    0x01354383ec22181ba11f10afd0ebceee9dc82bb164ad284a14a1efef82623355,
    0x012f53323fb1675f8070f1314dc45f043736c2455456e54279f75e0769152cb4,
    0x012980125ba9df2a22879ee3ab89faf0d0c9a3e2bb45828d63f809bef0691148,
    0x0123c994bb727b7fd8ace010cd70baaffd16cc91d283bcef3791b0d3daac35e3,
    0x011e2f2c9bf872c3e482daff3563cceb00be0fc3c2012fa8fef61cc6eb9518ef,
    0x0118b04fee22e6b68db05de50c04e7bd1bc0402e2eb7e0818d25dcff9c8e88f3,
    0x01134c7749892f6a1cd9075a24c1fe41e98131cdda17f7aded6c4b265238ed12,
    0x010e031ddf6a78c64ad22708b361f4e5a88d39fa5cd94654ef00163c2693fde4,
    0x0108d3c16de5717b36d444921d1d3d9317cfbe0d78c27fb44370ba720a8cb166,
    0x0103bde2336ed06f91f4e1734594c16008c311b703591ceebb897cad90669226,
    0x01fd8205c50af783f2d8cad8763e593b23d5048560061c94a32b13e8c6f4a197,
    0x01f3b9512b4644c8122cd82be8acf0d84e47973d3bf2663fc990e018220e3481,
    0x01ea20b586d03e4e2cbf070b675105fe98f2da150241002a265f9791bf2943aa,
    0x01e0b7466603038ea199f63985de3e89bdd6420de86befc3abb72f311bad6eed,
    0x01d77c1be19040358a262acb7c67bb5234199824527e3af4b1d18beb4c7fa1f7,
    0x01ce6e52862f2e0df85412d37f10cf272ceef9365bf7dbc0f3a899d332778cc2,
    0x01c58d0b3eb8508460863216a47f0e57393aeddde582a87ccb17204616681393,
    0x01bcd76b3eacce59b518233e6d00424827c1dc8f808393bc1e53eec1de22be50,
    0x01b44c9bed27587c60e85571e70c8ac5913a338683ebe85e5541e0ecca5ed35a,
    0x01abebcad03497250a7a49cd1b8204e48d971db5d03452b10f423db79acbba30,
    0x01a3b4297891204bd46e6ce6153c8ffdf1930f3f8850d3ec21744863b10be56f,
    0x019ba4ed6dcb04509fadd476e66053de171944460ab0335ea9a7cff76e480749,
    0x0193bd501ac50746988e967963fc3ad4ff3f6aec08d566a03084065f3f2e37f8,
    0x018bfc8eba99a6b9fe8cd0cefabe8d85370c14ea91297341795aba2310798260,
    0x018461ea45dc14ff859f828f5bc9087448eb2261248419366ab6f2eea4aa2d7f,
    0x017ceca760355c27cbdf0999339698ba2ff69b28810455e8a4a08e11ce31696c,
    0x01759c0e465be39004f898cba2b8c298ac6b351f41a029734f10fbdbca0fe56c,
    0x016e6f6abc639bbc095211fa9510e516d5588d4f67e569669c3a85f4d16257b6,
    0x0167660bfc651cae3f25c3783f7667e31a8f9362d5fd1fbee9d87c9cbf8d606c,
    0x01607f44a57a0b502a794b4ea81b3aad92e2086d2492954e8635b5b5ddbefad3,
    0x0159ba6aab0d22b3a3d88382f27ad3a1a238b5e77a9a58c16ad73aa7183259f6,
    0x015316d7447c46018f69673bb3bb71a62e75be61fe5d62c7a9c65ebc101c6d69,
    0x014c93e6dd0b07d0349ab665ee27afe8ede6d34238decd80b518c87dc60f7ffd,
    0x014630f904241b59cce8038de123f0ee4e104a38c03c68c8ac81db00ad5eed58,
    0x013fed705de82ba444c1b7b1548876ac1ef48cd4eb7ce7b6420cf13a070d2e28,
    0x0139c8b294089c1e37bb5b700aef720d7ba7bcac1dc680456492357491bf81c6,
    0x0133c22846ecbd83a04308e0dd48d49870e5d27fc199cf9fb2641c33f11e22c3,
    0x012dd93cff2009073758e7e044ddfebd4277b0ea8ec77b79434a7eb2a1dd843b,
    0x01280d5f1f07fac4ca969bc69c1d787c0c8bdf60be419e91673056c9d2a7589c,
    0x01225dffd4e02b658b8230ff418315b77c2f120c3ae2fa8a993f40e43cccf235,
    0x011cca930cfb4fa23480a9ea6c0493d7a2525f1e5931afe8997ab2ad1dfb737f,
    0x0117528f6447caf07c590fe316728f1545bcb7a8ae584b50616c16ae2c95a502,
    0x0111f56e1b16892a547e3f27e32879536c894cd4dadfaca6f617b818cf4440d0,
    0x010cb2ab0822d95e7884a17c5dd750fa2a442ecd232f582a098d41ac94e242e5,
    0x010789c48bda0a3b836f05b63f8d5749362ac2fb4043713f25f327e31bc01b91,
    0x01027a3b83e18ea9ac036046f1480b684249fdb2a10f7200ddfed55ccd34b41b,
    0x01fb07267db4ee5816a0a5d2513e1e466690649c4ea6edbfbb3d7252d98ae93b,
    0x01f14aa2e0c22512f884d14a9ee17a51895c2c324821a626bda3e8c5062d62b8,
    0x01e7bdfc4a8f1c0e941d0bf8fe9db7a7957d88cddc36b0c685477550980936a5,
    0x01de60477014e65b27eb4f001e47decf70f39279fe23e12632612087a2556b61,
    0x01d5309d8afbcd3e26cdd0924a7cbb418430e8df98d4321b7372712f4d9eba7c,
    0x01cc2e1c43652208ae04b51c3cbb7683ac6c24875096aaae9b4ae07eb9cf4c33,
    0x01c357e59a2240cc2022a24a0d03ab2e0b633fb11fc50b6778c39a8cab7ec9a4,
    0x01baad1fd356ab268962f9b0dcff9d9cea9f430c181150b246fc88fb66031ff7,
    0x01b22cf561832caf3151dbffb99fc9b697e5202c66a1d967d7b5bb2c8be6c196,
    0x01a9d694d0f804a7d13cc03ce0f45869108a3d0abb159df06afcc8a037d2b5ae,
    0x01a1a930b3ac1a81479f5bed6554f89e87dd42e7b43e1d6f68a832a141fb8569,
    0x0199a3ff8d774c7c43003c708c6307f911c831d242f9d06eaaa9163d01529e68,
    0x0191c63bc0adf13832122aac9b1560afdc4b60832ecbfbf9b7c96eb5c4f7d8a1,
    0x018a0f237b1bae5db678abe7f28ffde1d2b8cf74b0d018999dfe4858ad3783ea,
    0x01827df8a35bcfbec9c0bfc840f947aa109c798707d542f6f60667aa219e4fcb,
    0x017b1200c68d53469b1044ffbf82756a7b3e2cb8073d5adaef45a478af9fd773,
    0x0173ca850660e6e6c57bb65bfbc7f14dc6e74e701575094d63b436787ba7112b,
};

// pow5_inv_split 插出来的值的修正（每个 2 位）
const pow5_inv_errors = [154]u64{
    0x1144155514145504, 0x0000541555401141, 0x0000000000000000, 0x0154454000000000,
    0x4114105515544440, 0x0001001111500415, 0x4041411410011000, 0x5550114515155014,
    0x1404100041554551, 0x0515000450404410, 0x5054544401140004, 0x5155501005555105,
    0x1144141000105515, 0x0541500000500000, 0x1104105540444140, 0x4000015055514110,
    0x0054010450004005, 0x4155515404100005, 0x5155145045155555, 0x1511555515440558,
    0x5558544555515555, 0x0000000000000010, 0x5004000000000050, 0x1415510100000010,
    0x4545555444514500, 0x5155151555555551, 0x1441540144044554, 0x5150104045544400,
    0x5450545401444040, 0x5554455045501400, 0x4655155555555145, 0x1000010055455055,
    0x1000004000055004, 0x4455405104000005, 0x4500114504150545, 0x0000000014000000,
    0x5450000000000000, 0x5514551511445555, 0x4111501040555451, 0x4515445500054444,
    0x5101500104100441, 0x1545115155545055, 0x0000000000000000, 0x1554000000100000,
    0x5555545595551555, 0x5555051851455955, 0x5555555555555559, 0x0000400011001555,
    0x0000004400040000, 0x5455511555554554, 0x5614555544115445, 0x6455156145555155,
    0x5455855455415455, 0x5515555144555545, 0x0114400000145155, 0x0000051000450511,
    0x4455154554445100, 0x4554150141544455, 0x65955555559a5965, 0x5555555854559559,
    0x9569654559616595, 0x1040044040005565, 0x1010010500011044, 0x1554015545154540,
    0x4440555401545441, 0x1014441450550105, 0x4545400410504145, 0x5015111541040151,
    0x5145051154000410, 0x1040001044545044, 0x4001400000151410, 0x0540000044040000,
    0x0510555454411544, 0x0400054054141550, 0x1001041145001100, 0x0000000140000000,
    0x0000000014100000, 0x1544005454000140, 0x4050055505445145, 0x0011511104504155,
    0x5505544415045055, 0x1155154445515554, 0x0000000000004555, 0x0000000000000000,
    0x5101010510400004, 0x1514045044440400, 0x5515519555515555, 0x4554545441555545,
    0x1551055955551515, 0x0150000011505515, 0x0044005040400000, 0x0004001004010050,
    0x0000051004450414, 0x0114001101001144, 0x0401000001000001, 0x4500010001000401,
    0x0004100000005000, 0x0105000441101100, 0x0455455550454540, 0x5404050144105505,
    0x4101510540555455, 0x1055541411451555, 0x5451445110115505, 0x1154110010101545,
    0x1145140450054055, 0x5555565415551554, 0x1550559555555555, 0x5555541545045141,
    0x4555455450500100, 0x5510454545554555, 0x1510140115045455, 0x1001050040111510,
    0x5555454555555504, 0x9954155545515554, 0x6596656555555555, 0x0140410051555559,
    0x0011104010001544, 0x965669659a680501, 0x5655a55955556955, 0x4015111014404514,
    0x1414155554505145, 0x0540040011051404, 0x1010000000015005, 0x0010054050004410,
    0x5041104014000100, 0x4440010500100001, 0x1155510504545554, 0x0450151545115541,
    0x4000100400110440, 0x1004440010514440, 0x0000115050450000, 0x0545404455541500,
    0x1051051555505101, 0x5505144554544144, 0x4550545555515550, 0x0015400450045445,
    0x4514155400554415, 0x4555055051050151, 0x1511441450001014, 0x4544554510404414,
    0x4115115545545450, 0x5500541555551555, 0x5550010544155015, 0x0144414045545500,
    0x4154050001050150, 0x5550511111000145, 0x1114504055000151, 0x5104041101451040,
    0x0010501401051441, 0x0010501450504401, 0x4554585440044444, 0x5155555951450455,
    0x0040000400105555, 0x0000000000000001,
};

import std.core.random.{Random};

test "定几位小数：平常的数走的快路和大整数那条一位不差" {
    var r = Random.init(20270102);
    var x: [fixed64_len]u8 = undefined;
    var y: [fixed64_len]u8 = undefined;
    const same: Fn(f64, u32) !void = |v, p| => {
        const bits = #bit_cast(u64, #abs(v));
        const got = fixed_short(&x, bits, p) ?? return;
        try #expect(got == fixed64_long(&y, bits, p));
    };
    for v in [_]f64{
        0, 0.5, 1.5, 2.5, 0.05, 0.15, 0.25, 0.125, 0.375, 1e-5, 9.995, 99.9995, 0.0005, 1e15, 4503599627370495.5,
        5e-324, 2.2e-308
    } {
        for p in [0 as u32 .. 21) { try same(v, p); }
    }
    var quick: u32 = 0;
    for _ in [0..20_000) {
        const p = r.range(u32, 0, 19);
        try same((r.float() - 0.5) * 1000, p);
        try same(r.range(i64, 0, 1 << 40) as f64 / 1024, p); // 正好一半的多
        try same(#bit_cast(f64, r.next() >> 2), p); // 什么大小都有
        if (fixed_short(&x, #bit_cast(u64, r.float() * 1e6), 6) != null) quick += 1;
    }
    try #expect(quick == 20_000);
}
