//*
任意精度的整数 IntBig（std.md 第 4 节、docs/plan.md 第十五批的数的类型 ⑤；std.core.math 转出：math.IntBig）：绑在一块 arena 上，带运算符——
运算的结果和中间的临时值都在那块 arena 里，arena reset / deinit 时一起放；值本身不改（a + b 是新的一个），可以随便拷、共用。

    var arena = mem.Arena.init(mem.c_allocator());
    // 用完后调用 arena.deinit()，提前返回也要释放。
    const a = math.IntBig.parse(&arena, "123456789012345678901234567890").?;
    const b = a * a + 7;                     // 运算符；和 i64 混着写
    io.println($"{b} {b % 1000} {b:x}");

和 uN / iN 的分工（自己的判断，plan 记着）：uN 的宽度编译期定死、每次按整个宽度算；IntBig 按运行时的值长、运算是按 64 位一段的循环。
做法（自己定的，参考 Go 的 math/big 的 nat.go）：大小是低位在前的 u64 段（最高的一段不是 0，0 是空的）加一个符号；
乘法是逐段的（大的以后换 Karatsuba），除法是 Knuth 的算法 D（同 Go 的 divBasic：先规格化，估商、最多修正两次），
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
        const m = trimmed(limbs);
        return .{ .arena, .mag = dup(arena, m), .neg = neg and m.len > 0 };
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
        if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X' or s[1] == 'o' or s[1] == 'O' or s[1] == 'b' or s[1] == 'B')) {
            base = if (s[1] == 'x' or s[1] == 'X') 16 else if (s[1] == 'o' or s[1] == 'O') 8 else 2;
            s = s[2..];
        }
        // 一次收一段（十进制 19 位、别的进制 15 位以内），acc = acc × base^k + 这一段
        const chunk_digits: usize = if (base == 10) 19 else 15;
        var acc = Nat.init(arena);
        var chunk: u64 = 0;
        var mul: u64 = 1;
        var count: usize = 0;
        var any = false;
        for ch in s {
            if (ch == '_') continue;
            const d: u64 = if (ch >= '0' and ch <= '9') ch - '0' else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10 else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10 else 99;
            if (d >= base) return null;
            chunk = chunk * base + d;
            mul *= base;
            count += 1;
            any = true;
            if (count == chunk_digits) {
                acc.mul_add(mul, chunk);
                chunk = 0;
                mul = 1;
                count = 0;
            }
        }
        if (!any) return null;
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

    // 最大公约数（不是负的；gcd(0, 0) 是 0）
    pub fn gcd(a: IntBig, b: IntBig) IntBig {
        var x = a.abs();
        var y = b.abs();
        while (!y.is_zero()) {
            const r = x.divmod(y).r;
            x = y;
            y = r;
        }
        return x;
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
    pub fn format(self: IntBig, w: io.Writer, spec: fmt.Spec) io.Error!void {
        const sign_text = if (self.neg) "-" else if (spec.plus) "+" else "";
        if (self.mag.len == 0) return fmt.write_numeric(w, sign_text, "0", spec);
        return fmt.write_numeric(w, sign_text, self.digits(if (spec.base == 0) 10 else spec.base, spec.upper), spec);
    }

    // 绝对值的数字（在 arena 里）
    pub fn digits(self: IntBig, base: u8, upper: bool) []const u8 {
        if (self.mag.len == 0) return "0";
        const letters: u8 = if (upper) 'A' else 'a';
        // 每次除以 base^k（十进制 10^19、别的进制取 u64 装得下的最大幂），余数是低的 k 位数字
        var k: u32 = 0;
        var big_base: u64 = 1;
        while (big_base <= (0xffff_ffff_ffff_ffff as u64) / base) {
            big_base *= base;
            k += 1;
        }
        const max_digits = (self.bit_len() + 20) as usize; // 至多一位二进制一位数字
        const out = mem.alloc(self.arena.allocator(), u8, max_digits).!;
        var at = out.len;
        var cur = Nat.copy(self.arena, self.mag);
        while (cur.len > 0) {
            var rem = cur.div_small(big_base);
            const last = cur.len == 0;
            var j: u32 = 0;
            while (j < k and (!last or rem != 0)) {
                const d = #trunc(u8, rem % base);
                at -= 1;
                out[at] = if (d < 10) '0' + d else letters + (d - 10);
                rem /= base;
                j += 1;
            }
        }
        return out[at..];
    }
};

// ---------------------------------------------------------------- 大小（不带符号）的运算：低位在前、去掉高位的 0

fn trimmed(m: []const u64) []const u64 {
    var n = m.len;
    while (n > 0 and m[n - 1] == 0) n -= 1;
    return m[0..n];
}

fn dup(arena: *mem.Arena, m: []const u64) []const u64 {
    if (m.len == 0) return &.{};
    const out = mem.alloc(arena.allocator(), u64, m.len).!;
    for x, i in m, [0..) { out[i] = x; }
    return out;
}

fn nat_bits(m: []const u64) u64 {
    if (m.len == 0) return 0;
    return (m.len as u64) * 64 - (#clz(m[^1]) as u64);
}

fn nat_is_pow2(m: []const u64) bool {
    for x in m[0..^1] {
        if (x != 0) return false;
    }
    return #pop_count(m[^1]) == 1;
}

// 从第 at 位起的 64 位
fn nat_bits_at(m: []const u64, at: u64) u64 {
    const w = (at / 64) as usize; // 位位置是 u64，字的下标是 usize
    const s: u6 = #trunc(u6, at % 64);
    var v: u64 = if (w < m.len) m[w] >> s else 0;
    if (s != 0 and w + 1 < m.len) v |= m[w + 1] << ((64 - (s as u32)) as u6);
    return v;
}

// 第 at 位以下（不含）有没有 1
fn nat_any_below(m: []const u64, at: u64) bool {
    const w = (at / 64) as usize; // 位位置是 u64，字的下标是 usize
    for i in [0..#min(w, m.len)) {
        if (m[i] != 0) return true;
    }
    const s = at % 64;
    return w < m.len and s != 0 and (m[w] & ((1 << (s as u6)) - 1)) != 0;
}

pub fn nat_cmp(a: []const u64, b: []const u64) i32 {
    if (a.len != b.len) return if (a.len < b.len) -1 else 1;
    var i = a.len;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return if (a[i] < b[i]) -1 else 1;
    }
    return 0;
}

fn nat_add(arena: *mem.Arena, a: []const u64, b: []const u64) []const u64 {
    const long = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    const out = mem.alloc(arena.allocator(), u64, long.len + 1).!;
    var carry: u64 = 0;
    for x, i in long, [0..) {
        const s = (x as u128) + (if (i < short.len) short[i] else 0) + carry;
        out[i] = #trunc(u64, s);
        carry = #trunc(u64, s >> 64);
    }
    out[long.len] = carry;
    return trimmed(out);
}

// a - b（a >= b）
fn nat_sub(arena: *mem.Arena, a: []const u64, b: []const u64) []const u64 {
    const out = mem.alloc(arena.allocator(), u64, a.len).!;
    var borrow: u64 = 0;
    for x, i in a, [0..) {
        const y = if (i < b.len) b[i] else 0;
        const d = x -% y -% borrow;
        borrow = if (x < y or (x == y and borrow == 1)) 1 else 0;
        out[i] = d;
    }
    return trimmed(out);
}

fn nat_mul(arena: *mem.Arena, a: []const u64, b: []const u64) []const u64 {
    if (a.len == 0 or b.len == 0) return &.{};
    const out = mem.alloc(arena.allocator(), u64, a.len + b.len).!;
    for *x in out { x.* = 0; }
    for x, i in a, [0..) {
        if (x == 0) continue;
        var carry: u64 = 0;
        for y, j in b, [0..) {
            const p = (x as u128) * y + out[i + j] + carry;
            out[i + j] = #trunc(u64, p);
            carry = #trunc(u64, p >> 64);
        }
        out[i + b.len] = carry;
    }
    return trimmed(out);
}

fn nat_shl(arena: *mem.Arena, a: []const u64, s: u64) []const u64 {
    if (a.len == 0) return &.{};
    const words = (s / 64) as usize;
    const bits: u6 = #trunc(u6, s % 64);
    const out = mem.alloc(arena.allocator(), u64, a.len + words + 1).!;
    for *x in out { x.* = 0; }
    for x, i in a, [0..) {
        out[i + words] |= x << bits;
        if (bits != 0) out[i + words + 1] = x >> ((64 - (bits as u32)) as u6);
    }
    return trimmed(out);
}

fn nat_shr(arena: *mem.Arena, a: []const u64, s: u64) []const u64 {
    const words = (s / 64) as usize;
    if (words >= a.len) return &.{};
    const bits: u6 = #trunc(u6, s % 64);
    const out = mem.alloc(arena.allocator(), u64, a.len - words).!;
    for *x, i in out, [0..) {
        var v = a[i + words] >> bits;
        if (bits != 0 and i + words + 1 < a.len) v |= a[i + words + 1] << ((64 - (bits as u32)) as u6);
        x.* = v;
    }
    return trimmed(out);
}

const QuotRem = struct { q: []const u64, r: []const u64 };

// u / v（v 不是 0）
fn nat_divmod(arena: *mem.Arena, u: []const u64, v: []const u64) QuotRem {
    if (nat_cmp(u, v) < 0) return .{ .q = &.{}, .r = u };
    if (v.len == 1) {
        var q = Nat.copy(arena, u);
        const r = q.div_small(v[0]);
        return .{ .q = q.done(), .r = if (r == 0) &.{} else dup(arena, &.{r}) };
    }
    // Knuth 的算法 D（TAOCP 4.3.1；写法同 Go 的 nat.divBasic）：v 左移到最高位是 1，u 跟着移（多一段）
    const al = arena.allocator();
    const n = v.len;
    const m = u.len - n;
    const s: u6 = #trunc(u6, #clz(v[n - 1]));
    const vn = mem.alloc(al, u64, n).!;
    const un = mem.alloc(al, u64, u.len + 1).!;
    shift_into(vn, v, s);
    un[u.len] = if (s == 0) 0 else u[^1] >> ((64 - (s as u32)) as u6);
    shift_into(un[0..u.len], u, s);
    const q = mem.alloc(al, u64, m + 1).!;
    const vn1 = vn[n - 1];
    const vn2 = vn[n - 2];
    var j = m + 1;
    while (j > 0) {
        j -= 1;
        // 估商 qhat = (un[j+n], un[j+n-1]) / vn1，最多大 2；un[j+n] <= vn1 一直成立，相等时取最大的一段
        var qhat: u64 = 0xffff_ffff_ffff_ffff;
        const ujn = un[j + n];
        if (ujn != vn1) {
            const num = ((ujn as u128) << 64) | un[j + n - 1];
            qhat = #trunc(u64, num / vn1);
            var rhat: u128 = num % vn1;
            while ((qhat as u128) * vn2 > ((rhat << 64) | un[j + n - 2])) {
                qhat -= 1;
                rhat += vn1;
                if (rhat >> 64 != 0) break;
            }
        }
        // un[j .. j+n+1] -= qhat × vn；借位了说明大了 1，加回去
        var borrow: u64 = 0;
        var carry: u64 = 0;
        for i in [0..n) {
            const p = (qhat as u128) * vn[i] + carry;
            carry = #trunc(u64, p >> 64);
            const lo = #trunc(u64, p);
            const x = un[i + j];
            const d = x -% lo -% borrow;
            borrow = if (x < lo or (x == lo and borrow == 1)) 1 else 0;
            un[i + j] = d;
        }
        const top = un[j + n];
        un[j + n] = top -% carry -% borrow;
        if (top < carry or (top == carry and borrow == 1)) {
            qhat -= 1;
            var c: u64 = 0;
            for i in [0..n) {
                const sum = (un[i + j] as u128) + vn[i] + c;
                un[i + j] = #trunc(u64, sum);
                c = #trunc(u64, sum >> 64);
            }
            un[j + n] +%= c;
        }
        q[j] = qhat;
    }
    // 余数：un 的低 n 段右移回去
    const r = mem.alloc(al, u64, n).!;
    for i in [0..n) {
        var x = un[i] >> s;
        if (s != 0) x |= un[i + 1] << ((64 - (s as u32)) as u6);
        r[i] = x;
    }
    return .{ .q = trimmed(q), .r = trimmed(r) };
}

// dst = src << s（s < 64；丢掉最高处移出去的）
fn shift_into(dst: []u64, src: []const u64, s: u6) void {
    var i = src.len;
    while (i > 0) {
        i -= 1;
        var x = src[i] << s;
        if (s != 0 and i > 0) x |= src[i - 1] >> ((64 - (s as u32)) as u6);
        dst[i] = x;
    }
}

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

// 能原地长的大小（解析、除以小数时用）：在 arena 里，长的时候换一块更大的
const Nat = struct {
    arena: *mem.Arena,
    buf: []u64 = &.{},
    len: usize = 0,

    fn init(arena: *mem.Arena) Nat {
        return .{ .arena };
    }

    fn copy(arena: *mem.Arena, m: []const u64) Nat {
        var n = Nat{ .arena };
        n.reserve(m.len);
        for x, i in m, [0..) { n.buf[i] = x; }
        n.len = m.len;
        return n;
    }

    fn reserve(self: *Nat, want: usize) void {
        if (want <= self.buf.len) return;
        const nb = mem.alloc(self.arena.allocator(), u64, #max(want, self.buf.len * 2)).!;
        for i in [0..self.len) { nb[i] = self.buf[i]; }
        self.buf = nb;
    }

    // self = self × k + add
    fn mul_add(self: *Nat, k: u64, add: u64) void {
        var carry: u64 = add;
        for i in [0..self.len) {
            const p = (self.buf[i] as u128) * k + carry;
            self.buf[i] = #trunc(u64, p);
            carry = #trunc(u64, p >> 64);
        }
        if (carry != 0) {
            self.reserve(self.len + 1);
            self.buf[self.len] = carry;
            self.len += 1;
        }
    }

    // self /= k，返回余数
    fn div_small(self: *Nat, k: u64) u64 {
        var rem: u64 = 0;
        var i = self.len;
        while (i > 0) {
            i -= 1;
            const cur = ((rem as u128) << 64) | self.buf[i];
            self.buf[i] = #trunc(u64, cur / k);
            rem = #trunc(u64, cur % k);
        }
        while (self.len > 0 and self.buf[self.len - 1] == 0) self.len -= 1;
        return rem;
    }

    fn done(self: *const Nat) []const u64 {
        return self.buf[0..self.len];
    }
};

// ---------------------------------------------------------------- 测试（随机的大数和 Python 的整数对过，见 docs/std.md 第 4 节；这里是边上的）

import std.core.testing;

test "IntBig：四则、截断的除法、移位、比较、写法" {
    var arena = mem.Arena.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const a = IntBig.parse(&arena, "123456789012345678901234567890").?;
        const b = IntBig.parse(&arena, "-0xffff_ffff_ffff_ffff_ffff").?;
        #expect(fmt.alloc_print(arena.allocator(), $"{a * a}").! == "15241578753238836750495351562536198787501905199875019052100") catch |err| return err;
        #expect(fmt.alloc_print(arena.allocator(), $"{a / b} {a % b} {a.div_floor(b)} {b:x} {a >> 70} {b >> 70} {-a << 3}").! == "-102121 75387480132951065270715 -102122 -ffffffffffffffffffff 104571967 -1024 -987654312098765431209876543120") catch |err| return err;
        #expect(a > b and !(a == b) and a * 0 == 0 and (a - a).is_zero() and !(a - a).neg) catch |err| return err;
        #expect(IntBig.parse(&arena, "12a") == null and IntBig.parse(&arena, "") == null and IntBig.parse(&arena, "0b102") == null) catch |err| return err;
    };
    const result = run_checks();
    arena.deinit();
    return result;
}

test "IntBig：和整数类型互转（i128 的最小值、u256、装不下的）" {
    var arena = mem.Arena.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const m: i128 = -170141183460469231731687303715884105728;
        const w: u256 = 0xffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_fffe;
        #expect(IntBig.init(&arena, m).to(i128).? == m and IntBig.init(&arena, w).to(u256).? == w) catch |err| return err;
        #expect(IntBig.init(&arena, w).to(u64) == null and IntBig.init(&arena, -1 as i64).to(u8) == null and IntBig.init(&arena, 255 as i64).to(u8).? == 255) catch |err| return err;
        #expect(IntBig.init(&arena, w).to_f64() == 0x1p256 and (IntBig.init(&arena, 3 as i64) ** 200).bit_len() == 317) catch |err| return err;
        #expect(fmt.alloc_print(arena.allocator(), $"{IntBig.init(&arena, -42 as i64):08}|{IntBig.init(&arena, 7 as i64):>4}|").! == "-0000042|   7|") catch |err| return err;
    };
    const result = run_checks();
    arena.deinit();
    return result;
}
