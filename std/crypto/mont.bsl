//*
大数在奇数模 m 下的 Montgomery 运算（R = 2^(64n)，n 是 m 的字数，最多 64 个字即 4096 位）：
数是小端的 u64 数组（长度都是 n）。乘法用 CIOS（Koç 等，1996），比较、加减、选都不按数的值分支（常数时间）；
Ed25519 的标量（模 L）、P-256 的域和阶、RSA 的模数都用它。

    var m = Modulus.init(&modulus_limbs, &rr_buf);    // rr_buf 放 R^2 mod m
    m.mul(&out, &a, &b);                              // a·b·R⁻¹ mod m（a < R、b < m）
    m.mod_mul(&out, &a, &b);                          // a·b mod m
*//

pub const max_limbs: usize = 64;

pub const Modulus = struct {
    m: []const u64,
    n0: u64, // -m⁻¹ mod 2^64
    rr: []u64, // R^2 mod m

    // rr 的长度同 m；m 是奇数、最高的字不是 0
    pub fn init(m: []const u64, rr: []u64) Modulus {
        var self = Modulus{ .m, .n0 = 0 -% inverse64(m[0]), .rr };
        // R^2 mod m：从 1 开始翻倍 2·64·n 次（m 是公开的，这里不怕慢）
        for *x in rr { x.* = 0; }
        rr[0] = 1;
        for _ in [0 .. 2 * 64 * m.len) { self.add(rr, rr, rr); }
        return self;
    }

    // a·b·R⁻¹ mod m，结果小于 m（要 a < R、b < m）；out 可以是 a 或者 b
    pub fn mul(self: *const Modulus, out: []u64, a: []const u64, b: []const u64) void {
        const n = self.m.len;
        var t = #zero([max_limbs + 2]u64);
        for i in [0..n) {
            var c: u64 = 0;
            const bi = b[i] as u128;
            for j in [0..n) {
                const s = (t[j] as u128) + (a[j] as u128) * bi + (c as u128);
                t[j] = #trunc(u64, s);
                c = #trunc(u64, s >> 64);
            }
            const s1 = (t[n] as u128) + (c as u128);
            t[n] = #trunc(u64, s1);
            t[n + 1] = #trunc(u64, s1 >> 64);
            const q = t[0] *% self.n0;
            var s2 = (t[0] as u128) + (q as u128) * (self.m[0] as u128);
            c = #trunc(u64, s2 >> 64);
            for j in [1..n) {
                s2 = (t[j] as u128) + (q as u128) * (self.m[j] as u128) + (c as u128);
                t[j - 1] = #trunc(u64, s2);
                c = #trunc(u64, s2 >> 64);
            }
            s2 = (t[n] as u128) + (c as u128);
            t[n - 1] = #trunc(u64, s2);
            t[n] = t[n + 1] + #trunc(u64, s2 >> 64);
        }
        // t < 2m：减一次 m，借位了（而且 t[n] 是 0）就留原来的
        self.reduce_once(out, t[0..n], t[n]);
    }

    // a·b mod m（a < R、b < m）
    pub fn mod_mul(self: *const Modulus, out: []u64, a: []const u64, b: []const u64) void {
        var t = #zero([max_limbs]u64);
        self.mul(t[0..self.m.len], a, b);
        self.mul(out, t[0..self.m.len], self.rr);
    }

    // a mod m（a < R）
    pub fn reduce(self: *const Modulus, out: []u64, a: []const u64) void {
        var t = #zero([max_limbs]u64);
        var one = #zero([max_limbs]u64);
        one[0] = 1;
        self.mul(t[0..self.m.len], a, self.rr); // a·R mod m
        self.mul(out, t[0..self.m.len], one[0..self.m.len]);
    }

    // (a + b) mod m（a、b < m）
    pub fn add(self: *const Modulus, out: []u64, a: []const u64, b: []const u64) void {
        const n = self.m.len;
        var t = #zero([max_limbs]u64);
        var c: u64 = 0;
        for i in [0..n) {
            const s = (a[i] as u128) + (b[i] as u128) + (c as u128);
            t[i] = #trunc(u64, s);
            c = #trunc(u64, s >> 64);
        }
        self.reduce_once(out, t[0..n], c);
    }

    // (a - b) mod m（a、b < m）
    pub fn sub(self: *const Modulus, out: []u64, a: []const u64, b: []const u64) void {
        const n = self.m.len;
        var borrow: u64 = 0;
        var t = #zero([max_limbs]u64);
        for i in [0..n) {
            const d = (a[i] as u128) -% (b[i] as u128) -% (borrow as u128);
            t[i] = #trunc(u64, d);
            borrow = #trunc(u64, d >> 127);
        }
        // 借位了就加回 m
        const mask = 0 -% borrow;
        var c: u64 = 0;
        for i in [0..n) {
            const s = (t[i] as u128) + ((self.m[i] & mask) as u128) + (c as u128);
            out[i] = #trunc(u64, s);
            c = #trunc(u64, s >> 64);
        }
    }

    // t（高处还有一个字 hi）减 m 一次，不够减就留着
    fn reduce_once(self: *const Modulus, out: []u64, t: []const u64, hi: u64) void {
        const n = self.m.len;
        var d = #zero([max_limbs]u64);
        var borrow: u64 = 0;
        for i in [0..n) {
            const x = (t[i] as u128) -% (self.m[i] as u128) -% (borrow as u128);
            d[i] = #trunc(u64, x);
            borrow = #trunc(u64, x >> 127);
        }
        // hi 是 1：一定够减；hi 是 0：没借位才够减
        const take_d = hi | (borrow ^ 1);
        const mask = 0 -% take_d;
        for i in [0..n) { out[i] = (d[i] & mask) | (t[i] & ~mask); }
    }
};

// x⁻¹ mod 2^64（x 是奇数）：牛顿迭代，每次精度翻倍
fn inverse64(x: u64) u64 {
    var inv: u64 = 1;
    for _ in [0..6) { inv *%= 2 -% x *% inv; }
    return inv;
}

// a < b（常数时间；长度一样）
pub fn less(a: []const u64, b: []const u64) bool {
    var borrow: u64 = 0;
    for i in [0..a.len) {
        const x = (a[i] as u128) -% (b[i] as u128) -% (borrow as u128);
        borrow = #trunc(u64, x >> 127);
    }
    return borrow == 1;
}

// 32 个字节（小端）↔ 4 个字
pub fn limbs_le(out: []u64, b: []const u8) void {
    for i in [0..out.len) {
        var x: u64 = 0;
        for j in [0..8) { x |= (b[8 * i + j] as u64) << ((8 * j) as u6); }
        out[i] = x;
    }
}

pub fn bytes_le(out: []u8, x: []const u64) void {
    for i in [0..x.len) {
        for j in [0..8) { out[8 * i + j] = #trunc(u8, x[i] >> ((8 * j) as u6)); }
    }
}
