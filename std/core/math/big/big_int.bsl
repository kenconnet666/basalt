//*
任意精度的整数 IntBig（std.md 第 4 节、docs/plan.md 第十五批的数的类型 ⑤；std.core.math 转出：math.IntBig）：绑在一块 arena 上，带运算符——
运算的结果和中间的临时值都在那块 arena 里，arena reset / deinit 时一起放；值本身不改（a + b 是新的一个），可以随便拷、共用。

    var arena = mem.Arena.init(mem.c_allocator());
    // 用完后调用 arena.deinit()，提前返回也要释放。
    const a = math.IntBig.parse(&arena, "123456789012345678901234567890").!;
    const b = a * a + 7;                     // 运算符；和 i64 混着写
    io.println($"{b} {b % 1000} {b:x}");

和 uN / iN 的分工（自己的判断，plan 记着）：uN 的宽度编译期定死、每次按整个宽度算；IntBig 按运行时的值长、运算是按 64 位一段的循环。
做法（自己定的，参考 Go 的 math/big 的 nat.go）：大小是低位在前的 u64 段（最高的一段不是 0，0 是空的）加一个符号；
乘、除、写成十进制、读十进制，长的都不是平方级（nat.bsl），
/ 和 % 向 0 截断（同 basalt 的有符号整数，余数和被除数同号），除以 0 是 panic；>> 对负数向下取整（同算术右移）。
按位的 & | ^ 先不做（负数要按无限长的补码算，用到时再加）。
*//

import std.core.mem;
import std.core.io;
import std.core.fmt;

pub const IntBig = struct {
    arena: *mem.Arena,
    mag: []const u64 = &.{}, // 大小：低位在前，最高的一段不是 0；0 是空的
    neg: bool = false, // 0 不是负的

    // ------------------------------------------------------------ 造

    pub fn zero(arena: *mem.Arena) IntBig {
        return .{ .arena };
    }

    // 任何整数类型（u8 … u8388608、i2 … i8388608）
    pub fn init(arena: *mem.Arena, v: $T) IntBig {
        if (#bits(T) <= 64) {
            const w = v as i128;
            const m = if (w < 0) (-w) as u128 else w as u128; // i64 的最小值取反也装得下
            return IntBig.from_slice(arena, &.{#trunc(u64, m)}, w < 0);
        } else {
            // 一次取低 64 位：% 和 / 都向 0 截断，负数的余数是负的、取相反数（不对整个数取反，最小值也不溢出）
            var out: [#size_of(T) / 8 + 1]u64 = undefined;
            var n = v;
            var count: usize = 0;
            const base: T = (1 as T) << 64;
            while (n != 0) {
                const r = n % base;
                out[count] = #trunc(u64, if (#is_signed(T) and r < 0) -r else r);
                count += 1;
                n /= base;
            }
            return IntBig.from_slice(arena, out[0..count], #is_signed(T) and v < 0);
        }
    }

    // 低位在前的 u64 段（拷一份进 arena）
    pub fn from_slice(arena: *mem.Arena, limbs: []const u64, neg: bool) IntBig {
        const m = nat_trimmed(limbs);
        return .{ .arena, .mag = nat_dup(arena, m), .neg = neg and m.len > 0 };
    }

    // 十进制，或者 0x / 0o / 0b 开头；可以带 + / - 和 _；不是这些的给 null
    pub fn parse(arena: *mem.Arena, text: []const u8) ?IntBig {
        var s = text;
        var neg = false;
        if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
            neg = s[0] == '-';
            s = s[1..];
        }
        var base: u64 = 10;
        if (s.len > 2
                and s[0] == '0'
                and (s[1] == 'x' or s[1] == 'X' or s[1] == 'o' or s[1] == 'O' or s[1] == 'b' or s[1] == 'B')) {
            base = if (s[1] == 'x' or s[1] == 'X') 16 else if (s[1] == 'o' or s[1] == 'O') 8 else 2;
            s = s[2..];
        }
        // 一次收一段（十进制 19 位、别的进制 15 位以内），acc = acc × base^k + 这一段
        const chunk_digits: usize = if (base == 10) 19 else 15;
        var acc = Nat.init(arena);
        // 很长的先把一段段攒着，最后对半分着接起来；短的边读边接
        const long = s.len > 2000;
        var whole_chunk: u64 = 1; // base 的 chunk_digits 次方
        for _ in [0..chunk_digits) { whole_chunk *= base; }
        const parts: []u64 = if (long) mem.alloc(arena.backing, u64, s.len / chunk_digits) else &.{};
        defer mem.free(arena.backing, parts);
        var ready: usize = 0;
        var chunk: u64 = 0;
        var mul: u64 = 1;
        var count: usize = 0;
        var any = false;
        for ch in s {
            if (ch == '_') continue;
            const d: u64 = if (ch >= '0' and ch <= '9') ch - '0'
                else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10
                else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10
                else 99;
            if (d >= base) return null;
            chunk = chunk * base + d;
            mul *= base;
            count += 1;
            any = true;
            if (count == chunk_digits) {
                if (long) { parts[ready] = chunk; ready += 1; } else acc.mul_add(mul, chunk);
                chunk = 0;
                mul = 1;
                count = 0;
            }
        }
        if (!any) return null;
        if (long) {
            parts[0..ready].reverse(); // 低的在前
            acc = Nat.copy(arena, nat_join(arena, parts[0..ready], whole_chunk));
        }
        if (count > 0) acc.mul_add(mul, chunk);
        return .{ .arena, .mag = acc.done(), .neg = neg and acc.len > 0 };
    }

    // ------------------------------------------------------------ 看

    pub fn is_zero(self: IntBig) bool {
        return self.mag.len == 0;
    }

    // -1 / 0 / 1
    pub fn sign(self: IntBig) i32 {
        return if (self.mag.len == 0) 0 else if (self.neg) -1 else 1;
    }

    // 绝对值的二进制位数（0 是 0）
    pub fn bit_len(self: IntBig) u64 {
        return nat_bits(self.mag);
    }

    pub fn is_odd(self: IntBig) bool {
        return self.mag.len > 0 and (self.mag[0] & 1) == 1;
    }

    // 装得下 T 时是它的值
    pub fn to(self: IntBig, T: type) ?T {
        const bits = self.bit_len();
        const room: u64 = if (#is_signed(T)) #bits(T) - 1 else #bits(T);
        if (!#is_signed(T) and self.neg) return null;
        if (bits > room) {
            // 有符号的最小值：大小正好是 2^(N-1)
            if (#is_signed(T) and self.neg and bits == room + 1 and nat_is_pow2(self.mag)) {
                const one: T = 1;
                return -(one << (#bits(T) - 2)) * 2;
            }
            return null;
        }
        var v: T = 0;
        if (#bits(T) <= 64) {
            if (self.mag.len > 0) v = self.mag[0] as T;
        } else {
            var i = self.mag.len;
            while (i > 0) {
                i -= 1;
                v = (v << 64) | (self.mag[i] as T);
            }
        }
        if (#is_signed(T)) {
            if (self.neg) return -v;
        }
        return v;
    }

    // 最接近的 f64（就近、一样近取偶；太大的是无穷）
    pub fn to_f64(self: IntBig) f64 {
        const n = self.bit_len();
        if (n == 0) return 0;
        var v: f64 = 0;
        if (n <= 64) {
            v = self.mag[0] as f64;
        } else {
            // 取最高的 64 位，下面还有 1 就把最低位置 1（64 位比 f64 的 53 位多出好几位，粘住的位不改舍入）
            var top = nat_bits_at(self.mag, n - 64);
            if (nat_any_below(self.mag, n - 64)) top |= 1;
            v = ldexp(top as f64, (n - 64) as i64);
        }
        return if (self.neg) -v else v;
    }

    // ------------------------------------------------------------ 算

    pub fn abs(self: IntBig) IntBig {
        return .{ .arena = self.arena, .mag = self.mag };
    }

    pub fn negate(self: IntBig) IntBig {
        return .{ .arena = self.arena, .mag = self.mag, .neg = !self.neg and self.mag.len > 0 };
    }

    pub fn add(a: IntBig, b: IntBig) IntBig {
        if (a.neg == b.neg) return a.with(nat_add(a.arena, a.mag, b.mag), a.neg);
        const c = nat_cmp(a.mag, b.mag);
        if (c == 0) return IntBig.zero(a.arena);
        if (c > 0) return a.with(nat_sub(a.arena, a.mag, b.mag), a.neg);
        return a.with(nat_sub(a.arena, b.mag, a.mag), b.neg);
    }

    pub fn sub(a: IntBig, b: IntBig) IntBig {
        return a + (-b);
    }

    pub fn mul(a: IntBig, b: IntBig) IntBig {
        return a.with(nat_mul(a.arena, a.mag, b.mag), a.neg != b.neg);
    }

    // 商和余数（向 0 截断：余数和被除数同号）；除以 0 是 panic
    pub fn divmod(a: IntBig, b: IntBig) struct { q: IntBig, r: IntBig } {
        if (b.mag.len == 0) #panic("IntBig: division by zero");
        const qr = nat_divmod(a.arena, a.mag, b.mag);
        return .{ .q = a.with(qr.q, a.neg != b.neg), .r = a.with(qr.r, a.neg) };
    }

    // 向下取整的商（Python 的 //）：余数和除数同号时就是截断的那个，不然再减 1
    pub fn div_floor(a: IntBig, b: IntBig) IntBig {
        const qr = a.divmod(b);
        if (!qr.r.is_zero() and qr.r.neg != b.neg) return qr.q - 1;
        return qr.q;
    }

    pub fn pow(self: IntBig, n: u64) IntBig {
        var result = IntBig.init(self.arena, 1 as i64);
        var base = self;
        var e = n;
        while (e > 0) {
            if ((e & 1) == 1) result = result * base;
            e >>= 1;
            if (e > 0) base = base * base;
        }
        return result;
    }

    /// self 的 n 次方除以 m 的余数，在 [0, m) 里：中间一直不比 m 长多少（a ** n % m 先算出来的那个可能几百万位）
    @also_called("mod_pow", "modpow", "powm", "powmod", "exp_mod", "pow_modulo")
    pub fn pow_mod(self: IntBig, n: IntBig, m: IntBig) IntBig {
        if (m.sign() <= 0) #panic("IntBig.pow_mod: the modulus must be positive");
        if (n.neg) #panic("IntBig.pow_mod: the power can't be negative");
        var keep = mem.Arena.init(self.arena.backing); // self 除以 m 的余数
        defer keep.deinit();
        var here = mem.Arena.init(self.arena.backing); // 两块轮着用：算到哪，上一步的就放掉
        defer here.deinit();
        var there = mem.Arena.init(self.arena.backing);
        defer there.deinit();
        var x = nat_divmod(&keep, self.mag, m.mag).r;
        if (self.neg and x.len != 0) x = nat_sub(&keep, m.mag, x);
        var out = nat_divmod(&keep, &.{1}, m.mag).r;
        var i = nat_bits(n.mag);
        while (i > 0) {
            i -= 1;
            const a = if (i % 2 == 0) &here else &there;
            a.reset();
            out = nat_divmod(a, nat_mul(a, out, out), m.mag).r;
            if (nat_bits_at(n.mag, i) & 1 != 0) out = nat_divmod(a, nat_mul(a, out, x), m.mag).r;
        }
        return self.with(nat_dup(self.arena, out), false);
    }

    /// 平方根，向下取整；负的是 panic。n.sqrt() 的平方正好是 n 就是完全平方数
    @also_called("isqrt", "integer_sqrt", "int_sqrt", "root")
    pub fn sqrt(self: IntBig) IntBig {
        if (self.neg) #panic("IntBig.sqrt: a negative number");
        if (self.mag.len == 0) return self;
        // 牛顿法，从上面往下逼：每步对的位数翻倍
        var x = nat_shl(self.arena, &.{1}, (nat_bits(self.mag) + 1) / 2);
        while (true) {
            const y = nat_shr(self.arena, nat_add(self.arena, x, nat_divmod(self.arena, self.mag, x).q), 1);
            if (nat_cmp(y, x) >= 0) return self.with(x, false);
            x = y;
        }
    }

    /// 最大公约数（不是负的；gcd(0, 0) 是 0）
    pub fn gcd(a: IntBig, b: IntBig) IntBig {
        return a.with(nat_gcd(a.arena, a.mag, b.mag), false);
    }

    pub fn shl(self: IntBig, s: u64) IntBig {
        return self.with(nat_shl(self.arena, self.mag, s), self.neg);
    }

    // 向下取整（同算术右移：-5 >> 1 是 -3）
    pub fn shr(self: IntBig, s: u64) IntBig {
        const m = nat_shr(self.arena, self.mag, s);
        if (self.neg and nat_any_below(self.mag, s)) return self.with(nat_add(self.arena, m, &.{1}), true);
        return self.with(m, self.neg);
    }

    pub fn cmp(a: IntBig, b: IntBig) i32 {
        if (a.neg != b.neg) return if (a.neg) -1 else 1;
        const c = nat_cmp(a.mag, b.mag);
        return if (a.neg) -c else c;
    }

    fn with(self: IntBig, mag: []const u64, neg: bool) IntBig {
        return .{ .arena = self.arena, .mag, .neg = neg and mag.len > 0 };
    }

    fn of(self: IntBig, v: i64) IntBig {
        return IntBig.init(self.arena, v);
    }

    // ------------------------------------------------------------ 运算符（和 i64 混着写：两边都有）

    pub fn operator+(a: IntBig, b: IntBig) IntBig { return a.add(b); }
    pub fn operator+(a: IntBig, b: i64) IntBig { return a.add(a.of(b)); }
    pub fn operator+(a: i64, b: IntBig) IntBig { return b.of(a).add(b); }
    pub fn operator-(a: IntBig, b: IntBig) IntBig { return a.sub(b); }
    pub fn operator-(a: IntBig, b: i64) IntBig { return a.sub(a.of(b)); }
    pub fn operator-(a: i64, b: IntBig) IntBig { return b.of(a).sub(b); }
    pub fn operator-(a: IntBig) IntBig { return a.negate(); }
    pub fn operator*(a: IntBig, b: IntBig) IntBig { return a.mul(b); }
    pub fn operator*(a: IntBig, b: i64) IntBig { return a.mul(a.of(b)); }
    pub fn operator*(a: i64, b: IntBig) IntBig { return b.of(a).mul(b); }
    pub fn operator/(a: IntBig, b: IntBig) IntBig { return a.divmod(b).q; }
    pub fn operator/(a: IntBig, b: i64) IntBig { return a.divmod(a.of(b)).q; }
    pub fn operator%(a: IntBig, b: IntBig) IntBig { return a.divmod(b).r; }
    pub fn operator%(a: IntBig, b: i64) IntBig { return a.divmod(a.of(b)).r; }
    pub fn operator<<(a: IntBig, s: u64) IntBig { return a.shl(s); }
    pub fn operator>>(a: IntBig, s: u64) IntBig { return a.shr(s); }
    pub fn operator==(a: IntBig, b: IntBig) bool { return a.cmp(b) == 0; }
    pub fn operator==(a: IntBig, b: i64) bool { return a.cmp(a.of(b)) == 0; }
    pub fn operator==(a: i64, b: IntBig) bool { return b.cmp(b.of(a)) == 0; }
    pub fn operator<(a: IntBig, b: IntBig) bool { return a.cmp(b) < 0; }
    pub fn operator<(a: IntBig, b: i64) bool { return a.cmp(a.of(b)) < 0; }
    pub fn operator<(a: i64, b: IntBig) bool { return b.of(a).cmp(b) < 0; }
    pub fn operator**(a: IntBig, n: u64) IntBig { return a.pow(n); } // syntax.md 第 6.4 节的符号运算符

    // ------------------------------------------------------------ 写

    // {n}：十进制；{n:x} / {n:X} / {n:b} / {n:o}：别的进制（不带前缀）；宽度、对齐、补 0、+ 同整数
    pub fn format(self: IntBig, w: io.Writer, spec: fmt.Spec) !void {
        const sign_text = if (self.neg) "-" else if (spec.plus) "+" else "";
        if (self.mag.len == 0) return fmt.write_numeric(w, sign_text, "0", spec);
        return fmt.write_numeric(w, sign_text, self.digits(if (spec.base == 0) 10 else spec.base, spec.upper), spec);
    }

    // 绝对值的数字（在 arena 里）
    pub fn digits(self: IntBig, base: u8, upper: bool) []const u8 {
        if (self.mag.len == 0) return "0";
        // 最多这么多位：每位至少顶 log2(base) 取整那么多个二进制位
        const most = (self.bit_len() / (63 - #clz(base as u64)) as u64) as usize + 1;
        const room = mem.alloc(self.arena.allocator(), u8, most);
        return room[nat_digits(self.arena, self.mag, base, upper, room)..];
    }
};

// x × 2^e（分几步乘，免得 2^e 本身溢出）
fn ldexp(x: f64, e: i64) f64 {
    var v = x;
    var left = e;
    while (left > 1000) {
        v *= 0x1p1000;
        left -= 1000;
    }
    while (left < -1000) {
        v *= 0x1p-1000;
        left += 1000;
    }
    return v * #bit_cast(f64, ((left + 1023) as u64) << 52);
}

// ---------------------------------------------------------------- 测试（随机的大数和 Python 的整数对过，见 docs/std.md 第 4 节；这里是边上的）

import std.core.random.{Random};
import std.core.testing;

test "IntBig：四则、截断的除法、移位、比较、写法" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = IntBig.parse(&arena, "123456789012345678901234567890").!;
    const b = IntBig.parse(&arena, "-0xffff_ffff_ffff_ffff_ffff").!;
    try #expect(fmt.alloc_print(arena.allocator(), $"{a * a}")
        == "15241578753238836750495351562536198787501905199875019052100");
    try #expect(fmt.alloc_print(
        arena.allocator(), $"{a / b} {a % b} {a.div_floor(b)} {b:x} {a >> 70} {b >> 70} {-a << 3}"
    )
        == "-102121 75387480132951065270715 -102122 -ffffffffffffffffffff 104571967 -1024 -987654312098765431209876543120");
    try #expect(a > b and !(a == b) and a * 0 == 0 and (a - a).is_zero() and !(a - a).neg);
    try #expect(IntBig.parse(&arena, "12a") == null
        and IntBig.parse(&arena, "") == null
        and IntBig.parse(&arena, "0b102") == null);
}

test "IntBig：和整数类型互转（i128 的最小值、u256、装不下的）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const m: i128 = -170141183460469231731687303715884105728;
    const w: u256 = 0xffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_fffe;
    try #expect(IntBig.init(&arena, m).to(i128).! == m and IntBig.init(&arena, w).to(u256).! == w);
    try #expect(IntBig.init(&arena, w).to(u64) == null
        and IntBig.init(&arena, -1 as i64).to(u8) == null
        and IntBig.init(&arena, 255 as i64).to(u8).! == 255);
    try #expect(IntBig.init(&arena, w).to_f64() == 0x1p256 and (IntBig.init(&arena, 3 as i64) ** 200).bit_len() == 317);
    try #expect(fmt.alloc_print(
        arena.allocator(), $"{IntBig.init(&arena, -42 as i64):08}|{IntBig.init(&arena, 7 as i64):>4}|"
    ) == "-0000042|   7|");
}

test "IntBig：很长的乘、除、写出去、读回来（对半分着算的那几条路）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var r = Random.init(7);
    for bits in ([_]u64{ 1900, 2100, 4000, 9000, 30_000 }) {
        for other in ([_]u64{ 1, 1000, 3200, 6400, 12_500 }) {
            // 全是 1 的、一串 0 的最容易在进位上出错
            const x = some(&arena, &r, bits);
            const y = some(&arena, &r, other);
            try #expect((x + y) * (x - y) == x * x - y * y); // 平方、不一样长的乘
            const qr = x.divmod(y);
            try #expect(qr.q * y + qr.r == x and qr.r < y and !qr.r.neg);
            const back = (x * y + y - 1).divmod(y); // 余数最大的
            try #expect(back.q == x and back.r == y - 1);
        }
        const x = some(&arena, &r, bits);
        for text in ([_][]const u8{
            fmt.alloc_print(a, $"{x}"), fmt.alloc_print(a, $"0x{x:x}"), fmt.alloc_print(a, $"0o{x:o}"),
            fmt.alloc_print(a, $"0b{x:b}")
        }) {
            try #expect(IntBig.parse(&arena, text).! == x);
        }
    }
    // 10 的幂：对半分的时候低的一半全是 0，前面的 0 要补齐
    const ten = IntBig.init(&arena, 10 as i64).pow(5000);
    const shown = fmt.alloc_print(a, $"{ten}");
    try #expect(shown.len == 5001 and shown[0] == '1' and shown[1..].all(|c| => c == '0'));
    try #expect(fmt.alloc_print(a, $"{ten - 1}").all(|c| => c == '9'));
}

test "IntBig：最大公约数、乘方取余、平方根" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var r = Random.init(11);
    const big = |n: i64| => IntBig.init(&arena, n);
    for bits in ([_]u64{ 1, 64, 130, 700, 5000 }) {
        const g = some(&arena, &r, bits);
        const x = some(&arena, &r, 900);
        // 差一的两个互质，乘上 g 以后公约数就是 g；斐波那契挨着的两个走的步数最多
        try #expect((g * x).gcd(g * (x + 1)) == g
            and (g * x).gcd(g) == g
            and g.gcd(big(0)) == g
            and big(0).gcd(-g) == g);
        var a = big(1);
        var b = big(1);
        for _ in [0..700) { const c = a + b; b = a; a = c; }
        try #expect((a * g).gcd(b * g) == g);
        const s = g.sqrt();
        try #expect(s * s <= g and (s + 1) * (s + 1) > g and (x * x).sqrt() == x and (x * x - 1).sqrt() == x - 1);
        const m = g + 2;
        try #expect(x.pow_mod(big(13), m) == x ** 13 % m and (-x).pow_mod(big(3), m) == (-(x ** 3) % m + m) % m);
    }
    // 费马小定理：2^127 - 1 是质数
    const p = (big(1) << 127) - 1;
    try #expect(big(3).pow_mod(p - 1, p) == 1 and big(5).pow_mod(big(0), big(1)).is_zero());
}

test fn some(arena: *mem.Arena, r: *Random, bits: u64) IntBig {
    const one = IntBig.init(arena, 1 as i64);
    switch (r.below(4)) {
        0 => return (one << bits) - 1,
        1 => return (one << bits) - (one << bits / 2),
        2 => return (one << bits) + 1,
        else => {
            var x = one;
            while (x.bit_len() < bits) { x = (x << 64) + IntBig.init(arena, r.next()); }
            return x;
        },
    }
}
