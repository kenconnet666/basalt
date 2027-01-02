//*
大整数的大小（不带符号）：低位在前的 u64 段，最高的一段不是 0，0 是空的。IntBig、RatBig 用。
长的都不是平方级：乘是 Karatsuba，除是 Burnikel、Ziegler 的对半分，写成十进制、读十进制也对半分（2027-01-02；以前写一个五十万位的数要
十六秒）。中间的东西从 arena 底下的分配器另要、用完就放，arena 里只留结果。参考 Go 的 math/big（BSD）、Burnikel & Ziegler 1998。
*//

import std.core.mem;

pub fn nat_trimmed(m: []const u64) []const u64 {
    var n = m.len;
    while (n > 0 and m[n - 1] == 0) n -= 1;
    return m[0..n];
}

pub fn nat_dup(arena: *mem.Arena, m: []const u64) []const u64 {
    if (m.len == 0) return &.{};
    const out = mem.alloc(arena.allocator(), u64, m.len);
    for x, i in m, [0..) { out[i] = x; }
    return out;
}

pub fn nat_bits(m: []const u64) u64 {
    if (m.len == 0) return 0;
    return (m.len as u64) * 64 - (#clz(m[^1]) as u64);
}

pub fn nat_is_pow2(m: []const u64) bool {
    for x in m[0..^1] {
        if (x != 0) return false;
    }
    return #pop_count(m[^1]) == 1;
}

// 从第 at 位起的 64 位
pub fn nat_bits_at(m: []const u64, at: u64) u64 {
    const w = (at / 64) as usize; // 位位置是 u64，字的下标是 usize
    const s: u6 = #trunc(u6, at % 64);
    var v: u64 = if (w < m.len) m[w] >> s else 0;
    if (s != 0 and w + 1 < m.len) v |= m[w + 1] << ((64 - (s as u32)) as u6);
    return v;
}

// 第 at 位以下（不含）有没有 1
pub fn nat_any_below(m: []const u64, at: u64) bool {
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

pub fn nat_add(arena: *mem.Arena, a: []const u64, b: []const u64) []const u64 {
    const long = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    const out = mem.alloc(arena.allocator(), u64, long.len + 1);
    var carry: u64 = 0;
    for x, i in long, [0..) {
        const s = (x as u128) + (if (i < short.len) short[i] else 0) + carry;
        out[i] = #trunc(u64, s);
        carry = #trunc(u64, s >> 64);
    }
    out[long.len] = carry;
    return nat_trimmed(out);
}

// a - b（a >= b）
pub fn nat_sub(arena: *mem.Arena, a: []const u64, b: []const u64) []const u64 {
    const out = mem.alloc(arena.allocator(), u64, a.len);
    var borrow: u64 = 0;
    for x, i in a, [0..) {
        const y = if (i < b.len) b[i] else 0;
        const d = x -% y -% borrow;
        borrow = if (x < y or (x == y and borrow == 1)) 1 else 0;
        out[i] = d;
    }
    return nat_trimmed(out);
}

/// a × b。短的逐段乘；长的拆成两半乘三次（Karatsuba）；同一个数自己乘省一半
pub fn nat_mul(arena: *mem.Arena, a: []const u64, b: []const u64) []const u64 {
    if (a.len == 0 or b.len == 0) return &.{};
    const out = mem.alloc(arena.allocator(), u64, a.len + b.len);
    const n = #min(a.len, b.len);
    if (n < split_from) { mul_small(out, a, b); return nat_trimmed(out); }
    const room = mem.alloc(arena.backing, u64, 8 * n + 4096); // 中间的，用完就放
    defer mem.free(arena.backing, room);
    mul_to(out, a, b, room);
    return nat_trimmed(out);
}

// 短的那个有这么多段才拆开乘（2027-01-02 在 Broadwell 上量过 16～56，差不到一成）
const split_from: usize = 32;

fn mul_to(out: []u64, a0: []const u64, b0: []const u64, room: []u64) void {
    const a = if (a0.len >= b0.len) a0 else b0;
    const b = if (a0.len >= b0.len) b0 else a0;
    const n = b.len;
    if (n < split_from) return mul_small(out, a, b);
    if (a.len == n) return mul_even(out, a, b, room);
    // 一长一短：长的切成和短的一样长的一块块
    for *x in out { x.* = 0; }
    var at: usize = 0;
    while (at < a.len) {
        const part = a[at..#min(at + n, a.len)];
        const p = room[0 .. part.len + n];
        mul_to(p, part, b, room[part.len + n ..]);
        _ = add_at(out[at..], p);
        at += n;
    }
}

// 一样长的：(a1·B + a0)(b1·B + b0)，中间那项用 (a0 + a1)(b0 + b1) 减两头
fn mul_even(out: []u64, a: []const u64, b: []const u64, room: []u64) void {
    const n = a.len;
    if (n < split_from) return mul_small(out, a, b);
    const m = (n + 1) / 2;
    mul_even(out[0 .. 2 * m], a[0..m], b[0..m], room);
    mul_even(out[2 * m .. 2 * n], a[m..n], b[m..n], room);
    const x = room[0 .. m + 1];
    sum_to(x, a[0..m], a[m..n]);
    const same = a.ptr == b.ptr;
    const y = if (same) x else room[m + 1 .. 2 * m + 2];
    if (!same) sum_to(y, b[0..m], b[m..n]);
    const mid = room[2 * m + 2 .. 4 * m + 4];
    mul_even(mid, x, y, room[4 * m + 4 ..]);
    sub_at(mid, out[0 .. 2 * m]);
    sub_at(mid, out[2 * m .. 2 * n]);
    _ = add_at(out[m .. 2 * n], nat_trimmed(mid));
}

fn mul_small(out: []u64, a: []const u64, b: []const u64) void {
    for *x in out { x.* = 0; }
    if (a.ptr == b.ptr and a.len == b.len) return square_small(out, a);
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
}

// 两个不同的段只乘一回，翻倍，再加上各段自己的平方
fn square_small(out: []u64, a: []const u64) void {
    const n = a.len;
    for i in [0..n) {
        var carry: u64 = 0;
        for j in [i + 1 .. n) {
            const p = (a[i] as u128) * a[j] + out[i + j] + carry;
            out[i + j] = #trunc(u64, p);
            carry = #trunc(u64, p >> 64);
        }
        out[i + n] = carry;
    }
    var high: u64 = 0;
    var carry: u64 = 0;
    for i in [0..n) {
        const q = (a[i] as u128) * a[i];
        const lo = out[2 * i];
        const hi = out[2 * i + 1];
        const s = ((lo << 1 | high) as u128) + #trunc(u64, q) + carry;
        out[2 * i] = #trunc(u64, s);
        const t = ((hi << 1 | lo >> 63) as u128) + #trunc(u64, q >> 64) + #trunc(u64, s >> 64);
        out[2 * i + 1] = #trunc(u64, t);
        carry = #trunc(u64, t >> 64);
        high = hi >> 63;
    }
}

// out = a + b（a 不比 b 短，out 比 a 多一段）
fn sum_to(out: []u64, a: []const u64, b: []const u64) void {
    var carry: u64 = 0;
    for x, i in a, [0..) {
        const s = (x as u128) + (if (i < b.len) b[i] else 0) + carry;
        out[i] = #trunc(u64, s);
        carry = #trunc(u64, s >> 64);
    }
    out[a.len] = carry;
}

// out += x，给最后的进位
fn add_at(out: []u64, x: []const u64) u64 {
    var carry: u64 = 0;
    for i in [0..x.len) {
        const s = (out[i] as u128) + x[i] + carry;
        out[i] = #trunc(u64, s);
        carry = #trunc(u64, s >> 64);
    }
    var i = x.len;
    while (carry != 0 and i < out.len) : (i += 1) {
        out[i] +%= 1;
        carry = if (out[i] == 0) 1 else 0;
    }
    return carry;
}

// out -= x（out 不比 x 小）
fn sub_at(out: []u64, x: []const u64) void {
    var borrow: u64 = 0;
    for i in [0..x.len) {
        const was = out[i];
        out[i] = was -% x[i] -% borrow;
        borrow = if (was < x[i] or (was == x[i] and borrow == 1)) 1 else 0;
    }
    var i = x.len;
    while (borrow != 0 and i < out.len) : (i += 1) {
        borrow = if (out[i] == 0) 1 else 0;
        out[i] -%= 1;
    }
}

pub fn nat_shl(arena: *mem.Arena, a: []const u64, s: u64) []const u64 {
    if (a.len == 0) return &.{};
    const words = (s / 64) as usize;
    const bits: u6 = #trunc(u6, s % 64);
    const out = mem.alloc(arena.allocator(), u64, a.len + words + 1);
    for *x in out { x.* = 0; }
    for x, i in a, [0..) {
        out[i + words] |= x << bits;
        if (bits != 0) out[i + words + 1] = x >> ((64 - (bits as u32)) as u6);
    }
    return nat_trimmed(out);
}

pub fn nat_shr(arena: *mem.Arena, a: []const u64, s: u64) []const u64 {
    const words = (s / 64) as usize;
    if (words >= a.len) return &.{};
    const bits: u6 = #trunc(u6, s % 64);
    const out = mem.alloc(arena.allocator(), u64, a.len - words);
    for *x, i in out, [0..) {
        var v = a[i + words] >> bits;
        if (bits != 0 and i + words + 1 < a.len) v |= a[i + words + 1] << ((64 - (bits as u32)) as u6);
        x.* = v;
    }
    return nat_trimmed(out);
}

/// u / v（v 不是 0）。除数、商都长的对半分着除（Burnikel、Ziegler），里头靠乘法；别的是 Knuth 的算法 D
pub fn nat_divmod(arena: *mem.Arena, u: []const u64, v: []const u64) QuotRem {
    if (v.len < divide_from or u.len < v.len + divide_from) return divmod_small(arena, u, v);
    // 除数补到 n 段、最高位是 1：n 是（不到 divide_from 的一截）× 2 的几次方，一路能对半分
    var pieces: usize = 1;
    while (v.len.div_ceil(pieces) >= divide_from) pieces *= 2;
    const n = v.len.div_ceil(pieces) * pieces;
    const shift = (n as u64) * 64 - nat_bits(v);
    const al = arena.allocator();
    const keep = mem.alloc(arena.backing, u64, n);
    defer mem.free(arena.backing, keep);
    for *x in keep { x.* = 0; }
    var own = mem.Arena.init(arena.backing);
    defer own.deinit();
    for x, i in nat_shl(&own, v, shift), [0..) { keep[i] = x; }
    const long = nat_shl(arena, u, shift);
    const blocks = #max(((nat_bits(long) + 1).div_ceil((n as u64) * 64)) as usize, 2); // 最高的一块比除数小
    const q = mem.alloc(al, u64, (blocks - 1) * n);
    const z = mem.alloc(al, u64, 2 * n); // 上一回的余数在高处，接下来的一块在低处
    block_of(z[n..], long, blocks - 1, n);
    var i = blocks - 1;
    while (i > 0) {
        i -= 1;
        block_of(z[0..n], long, i, n);
        own.reset();
        const r = mem.alloc(own.allocator(), u64, n);
        half_divide(q[i * n .. (i + 1) * n], r, z, keep, &own);
        for x, k in r, [0..) { z[n + k] = x; }
    }
    return .{ .q = nat_trimmed(q), .r = nat_shr(arena, nat_trimmed(z[n..]), shift) };
}

const divide_from: usize = 48; // 除数和商都有这么多段才分着除（24～48 量不出差别）

// m 的第 i 块（每块 n 段，后面不够的是 0）
fn block_of(out: []u64, m: []const u64, i: usize, n: usize) void {
    for *x, k in out, [0..) { const at = i * n + k; x.* = if (at < m.len) m[at] else 0; }
}

// a（2n 段）/ b（n 段，最高位是 1）：商 n 段、余数 n 段；a 的高一半比 b 小
fn half_divide(q: []u64, r: []u64, a: []const u64, b: []const u64, own: *mem.Arena) void {
    const n = b.len;
    if (n % 2 != 0 or n < divide_from) {
        const qr = divmod_small(own, nat_trimmed(a), b);
        block_of(q, qr.q, 0, n);
        block_of(r, qr.r, 0, n);
        return;
    }
    const h = n / 2;
    const t = mem.alloc(own.allocator(), u64, 3 * h);
    third_divide(q[h..n], t[h .. 3 * h], a[h .. 2 * n], b, own);
    for i in [0..h) { t[i] = a[i]; }
    third_divide(q[0..h], r, t, b, own);
}

// a（3h 段）/ b（2h 段）：商 h 段、余数 2h 段
fn third_divide(q: []u64, r: []u64, a: []const u64, b: []const u64, own: *mem.Arena) void {
    const h = q.len;
    const rest = mem.alloc(own.allocator(), u64, 2 * h + 1); // 先拿 b 的高一半除：余数接上 a 最低的一截
    for i in [0..h) { rest[i] = a[i]; }
    rest[2 * h] = 0;
    if (cmp_same(a[2 * h .. 3 * h], b[h .. 2 * h]) < 0) {
        half_divide(q, rest[h .. 2 * h], a[h .. 3 * h], b[h .. 2 * h], own);
    } else { // 两个高的一样大：商取最大的
        for *x in q { x.* = 0xffff_ffff_ffff_ffff; }
        for i in [0..h) { rest[h + i] = a[h + i]; }
        rest[2 * h] = add_at(rest[h .. 2 * h], b[h .. 2 * h]);
    }
    const product = nat_mul(own, q, b[0..h]);
    const d = mem.alloc(own.allocator(), u64, 2 * h + 1);
    block_of(d, product, 0, 2 * h + 1);
    while (cmp_same(rest, d) < 0) { // 商最多大 2
        sub_at(q, &.{1});
        rest[2 * h] +%= add_at(rest[0 .. 2 * h], b);
    }
    sub_at(rest, d);
    for i in [0 .. 2 * h) { r[i] = rest[i]; }
}

// 一样长的比大小（高处可以有 0）
fn cmp_same(a: []const u64, b: []const u64) i32 {
    var i = a.len;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return if (a[i] < b[i]) -1 else 1;
    }
    return 0;
}

pub const QuotRem = struct { q: []const u64, r: []const u64 };

// Knuth 的算法 D：平方级
fn divmod_small(arena: *mem.Arena, u: []const u64, v: []const u64) QuotRem {
    if (nat_cmp(u, v) < 0) return .{ .q = &.{}, .r = u };
    if (v.len == 1) {
        var q = Nat.copy(arena, u);
        const r = q.div_small(v[0]);
        return .{ .q = q.done(), .r = if (r == 0) &.{} else nat_dup(arena, &.{r}) };
    }
    // Knuth 的算法 D（TAOCP 4.3.1；写法同 Go 的 nat.divBasic）：v 左移到最高位是 1，u 跟着移（多一段）
    const al = arena.allocator();
    const n = v.len;
    const m = u.len - n;
    const s: u6 = #trunc(u6, #clz(v[n - 1]));
    const vn = mem.alloc(al, u64, n);
    const un = mem.alloc(al, u64, u.len + 1);
    shift_into(vn, v, s);
    un[u.len] = if (s == 0) 0 else u[^1] >> ((64 - (s as u32)) as u6);
    shift_into(un[0..u.len], u, s);
    const q = mem.alloc(al, u64, m + 1);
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
    const r = mem.alloc(al, u64, n);
    for i in [0..n) {
        var x = un[i] >> s;
        if (s != 0) x |= un[i + 1] << ((64 - (s as u32)) as u6);
        r[i] = x;
    }
    return .{ .q = nat_trimmed(q), .r = nat_trimmed(r) };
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

// 能原地长的大小（解析、除以小数时用）：在 arena 里，长的时候换一块更大的
pub const Nat = struct {
    arena: *mem.Arena,
    buf: []u64 = &.{},
    len: usize = 0,

    pub fn init(arena: *mem.Arena) Nat {
        return .{ .arena };
    }

    pub fn copy(arena: *mem.Arena, m: []const u64) Nat {
        var n = Nat{ .arena };
        n.reserve(m.len);
        for x, i in m, [0..) { n.buf[i] = x; }
        n.len = m.len;
        return n;
    }

    fn reserve(self: *Nat, want: usize) void {
        if (want <= self.buf.len) return;
        const nb = mem.alloc(self.arena.allocator(), u64, #max(want, self.buf.len * 2));
        for i in [0..self.len) { nb[i] = self.buf[i]; }
        self.buf = nb;
    }

    // self = self × k + add
    pub fn mul_add(self: *Nat, k: u64, add: u64) void {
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
    pub fn div_small(self: *Nat, k: u64) u64 {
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

    // 除以 k 的余数，自己不变
    fn rest_of(self: *const Nat, k: u64) u64 {
        var rem: u64 = 0;
        var i = self.len;
        while (i > 0) {
            i -= 1;
            rem = #trunc(u64, (((rem as u128) << 64) | self.buf[i]) % k);
        }
        return rem;
    }

    pub fn done(self: *const Nat) []const u64 {
        return self.buf[0..self.len];
    }
};

// ---------------------------------------------------------------- 最大公约数

/// 最大公约数。长的照 Lehmer：拿两个数最高的 64 位先走好多步辗转相除，再一次更新整个数；中间只用四块缓冲
pub fn nat_gcd(arena: *mem.Arena, a: []const u64, b: []const u64) []const u64 {
    const big = if (nat_cmp(a, b) >= 0) a else b;
    const small = if (nat_cmp(a, b) >= 0) b else a;
    if (small.len == 0) return big;
    const n = big.len;
    const room = mem.alloc(arena.backing, u64, 4 * n);
    defer mem.free(arena.backing, room);
    var own = mem.Arena.init(arena.backing);
    defer own.deinit();
    var x = room[0..n];
    var y = room[n .. 2 * n];
    var p = room[2 * n .. 3 * n];
    var q = room[3 * n .. 4 * n];
    block_of(x, big, 0, n);
    block_of(y, small, 0, n);
    var high = n; // x、y 现在几段
    var low = small.len;
    while (low > 1) {
        const s = steps_of(x[0..high], y[0..low]);
        if (s.v0 == 0) { // 差得太远，头 64 位看不出商：老老实实除一回
            const r = nat_divmod(&own, x[0..high], y[0..low]).r;
            block_of(x[0..high], r, 0, high);
            const was = x;
            x = y;
            y = was;
            high = low;
            low = r.len;
            own.reset();
            continue;
        }
        if (s.even) { weigh(p[0..high], x, s.u0, y, s.v0); weigh(q[0..high], y, s.v1, x, s.u1); }
        else { weigh(p[0..high], y, s.v0, x, s.u0); weigh(q[0..high], x, s.u1, y, s.v1); }
        const was = .{ x, y };
        x = p;
        y = q;
        p = was.0;
        q = was.1;
        low = nat_trimmed(y[0..high]).len;
        high = nat_trimmed(x[0..high]).len;
    }
    if (low == 0) return nat_dup(arena, x[0..high]);
    // 小的只剩一段
    var u = y[0];
    var v = Nat.copy(&own, x[0..high]).rest_of(u);
    while (v != 0) { const r = u % v; u = v; v = r; }
    return nat_dup(arena, &.{u});
}

// 新的 x、y 是原来两个数的几倍：even 时 u0·x - v0·y 和 v1·y - u1·x，不然反过来
const Steps = struct { u0: u64, u1: u64, v0: u64, v1: u64, even: bool };

// 只看最高的 64 位能走几步；Collins 的条件保证每一步的商和看整个数的一样。v0 是 0：一步也走不了
fn steps_of(x: []const u64, y: []const u64) Steps {
    const at = nat_bits(x) - 64;
    var a = nat_bits_at(x, at);
    var b = nat_bits_at(y, at);
    var s = Steps{ .u0 = 0, .u1 = 1, .v0 = 0, .v1 = 0, .even = false };
    var u2: u64 = 0;
    var v2: u64 = 1;
    while (b >= v2 and a - b >= s.v1 + v2) {
        const k = a / b;
        const r = a % b;
        a = b;
        b = r;
        const u = s.u1 + k * u2;
        const v = s.v1 + k * v2;
        s = .{ .u0 = s.u1, .u1 = u2, .v0 = s.v1, .v1 = v2, .even = !s.even };
        u2 = u;
        v2 = v;
    }
    return s;
}

// out = a·x - b·y（不会是负的）
fn weigh(out: []u64, x: []const u64, a: u64, y: []const u64, b: u64) void {
    var up: u64 = 0;
    var down: u64 = 0;
    var borrow: u64 = 0;
    for *o, i in out, [0..) {
        const p = (x[i] as u128) * a + up;
        const q = (y[i] as u128) * b + down;
        up = #trunc(u64, p >> 64);
        down = #trunc(u64, q >> 64);
        const lo = #trunc(u64, p);
        const sub = #trunc(u64, q);
        o.* = lo -% sub -% borrow;
        borrow = if (lo < sub or (lo == sub and borrow == 1)) 1 else 0;
    }
}

// ---------------------------------------------------------------- 写成别的进制、读回来

/// 大小写成 base 进制的字，写在 out 的末尾，给从第几个起是。2 的幂直接取位；别的长的对半分：除以 base 的一个大幂，两边各写各的
pub fn nat_digits(arena: *mem.Arena, m: []const u64, base: u8, upper: bool, out: []u8) usize {
    const letters: []const u8 = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    if (#pop_count(base) == 1) {
        const k = #ctz(base) as u64;
        const count = nat_bits(m).div_ceil(k) as usize;
        for i in [0..count) { out[out.len - 1 - i] = letters[(nat_bits_at(m, i as u64 * k) & (base - 1)) as usize]; }
        return out.len - count;
    }
    const c = Chunk.of(base);
    var own = mem.Arena.init(arena.backing);
    defer own.deinit();
    var ladder: [64][]const u64 = undefined; // 第 i 个是 c.big 的 leaf · 2^i 次方
    var steps: usize = 0;
    if (m.len > 2 * leaf) {
        var p: []const u64 = &.{1};
        for _ in [0..leaf) { p = nat_mul(&own, p, &.{c.big}); }
        while (true) {
            ladder[steps] = p;
            steps += 1;
            if (p.len * 2 > m.len + 1) break;
            p = nat_mul(&own, p, p);
        }
    }
    write_part(&own, m, &c, letters, ladder[0..steps], out);
    var at: usize = 0;
    while (at < out.len and out[at] == '0') at += 1;
    return at;
}

const leaf: usize = 30; // 短到这么多段就一段段地除

// 一个 u64 装得下的 base 的最大幂、是几位
const Chunk = struct {
    big: u64,
    digits: usize,
    base: u64,

    fn of(base: u8) Chunk {
        var out = Chunk{ .big = 1, .digits = 0, .base = base };
        while (out.big <= (0xffff_ffff_ffff_ffff as u64) / base) { out.big *= base; out.digits += 1; }
        return out;
    }
};

// m 写满 out，前面不够的补 0
fn write_part(
    own: *mem.Arena, m: []const u64, c: *const Chunk, letters: []const u8, ladder: []const []const u64, out: []u8
) void {
    var steps = ladder.len;
    while (steps > 0 and nat_cmp(m, ladder[steps - 1]) < 0) steps -= 1; // 比这个幂小：高的一半全是 0
    if (steps == 0 or m.len <= leaf) {
        var cur = Nat.copy(own, m);
        var at = out.len;
        while (cur.len > 0) {
            var rem = cur.div_small(c.big);
            for _ in [0..c.digits) {
                if (at == 0) break;
                at -= 1;
                out[at] = letters[(rem % c.base) as usize];
                rem /= c.base;
            }
        }
        for *x in out[0..at] { x.* = '0'; }
        return;
    }
    const low = c.digits * leaf << ((steps - 1) as u6); // 低的一半几位
    const qr = nat_divmod(own, m, ladder[steps - 1]);
    write_part(own, qr.q, c, letters, ladder[0 .. steps - 1], out[0 .. out.len - low]);
    write_part(own, qr.r, c, letters, ladder[0 .. steps - 1], out[out.len - low ..]);
}

/// 一段段（各是 big 进制的一位，低的在前）接成一个大小：长的对半分，高的一半乘上 big 的幂再加低的
pub fn nat_join(arena: *mem.Arena, parts: []const u64, big: u64) []const u64 {
    var own = mem.Arena.init(arena.backing);
    defer own.deinit();
    var ladder: [64][]const u64 = undefined; // 第 i 个是 big 的 2^i 次方
    var steps: usize = 0;
    var covers: usize = 1;
    while (covers < parts.len) : (covers *= 2) {
        ladder[steps] = if (steps == 0) nat_dup(&own, &.{big}) else nat_mul(&own, ladder[steps - 1], ladder[steps - 1]);
        steps += 1;
    }
    return nat_dup(arena, join_part(&own, parts, big, ladder[0..steps]));
}

fn join_part(own: *mem.Arena, parts: []const u64, big: u64, ladder: []const []const u64) []const u64 {
    if (parts.len <= 2 * leaf) {
        var acc = Nat.init(own);
        for i in [0..parts.len) { acc.mul_add(big, parts[parts.len - 1 - i]); }
        return nat_trimmed(acc.done());
    }
    var steps = ladder.len;
    while ((1 as usize) << ((steps - 1) as u6) >= parts.len) steps -= 1;
    const low = (1 as usize) << ((steps - 1) as u6);
    const high = nat_mul(own, join_part(own, parts[low..], big, ladder), ladder[steps - 1]);
    return nat_add(own, high, join_part(own, parts[0..low], big, ladder));
}
