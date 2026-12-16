//*
SHA-2（FIPS 180-4）：SHA-224 / SHA-256（32 位的字、64 轮）和 SHA-384 / SHA-512（64 位的字、80 轮）。
同一族的只差初值和输出的长度，各用一个泛型的核：Sha32(V) / Sha64(V)，V 给初值和输出长度。

    var h = Sha256.init();
    h.update("abc");
    const digest = h.final();          // [32]u8
    const d2 = Sha256.hash("abc");     // 一次算完
*//

import std.core.mem;

const V224 = struct {
    pub const out: usize = 28;
    pub const iv = [8]u32{ 0xc1059ed8, 0x367cd507, 0x3070dd17, 0xf70e5939, 0xffc00b31, 0x68581511, 0x64f98fa7, 0xbefa4fa4 };
};
const V256 = struct {
    pub const out: usize = 32;
    pub const iv = [8]u32{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
};
const V384 = struct {
    pub const out: usize = 48;
    pub const iv = [8]u64{ 0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939, 0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4 };
};
const V512 = struct {
    pub const out: usize = 64;
    pub const iv = [8]u64{ 0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179 };
};

pub const Sha224 = Sha32(V224);
pub const Sha256 = Sha32(V256);
pub const Sha384 = Sha64(V384);
pub const Sha512 = Sha64(V512);

const k32 = [64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

const k64 = [80]u64{
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc, 0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2, 0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65, 0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4, 0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df, 0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30, 0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8, 0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec, 0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178, 0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c, 0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
};

// SHA-224 / SHA-256
pub const Sha32(V: type) = struct {
    pub const digest_len: usize = V.out;
    pub const block_len: usize = 64;

    h: [8]u32 = V.iv,
    buf: [64]u8 = undefined,
    buf_len: usize = 0,
    total: u64 = 0,

    pub fn init() Self {
        return .{};
    }

    pub fn update(self: *Self, data: []const u8) void {
        var p = data;
        self.total += p.len;
        if (self.buf_len > 0) {
            const n = #min(64 - self.buf_len, p.len);
            mem.copy(self.buf[self.buf_len .. self.buf_len + n], p[0..n]);
            self.buf_len += n;
            p = p[n..];
            if (self.buf_len < 64) return;
            compress32(&self.h, &self.buf);
            self.buf_len = 0;
        }
        while (p.len >= 64) {
            compress32(&self.h, p[0..64]);
            p = p[64..];
        }
        mem.copy(self.buf[0..p.len], p);
        self.buf_len = p.len;
    }

    pub fn final(self: *Self) [V.out]u8 {
        const bits = self.total * 8;
        var pad = #zero([72]u8);
        pad[0] = 0x80;
        const n = if (self.buf_len < 56) 56 - self.buf_len else 120 - self.buf_len;
        for i in [0..8) { pad[n + i] = #trunc(u8, bits >> ((56 - 8 * i) as u6)); }
        self.update(pad[0 .. n + 8]);
        var out: [V.out]u8 = undefined;
        for i in [0 .. V.out / 4) {
            for j in [0..4) { out[4 * i + j] = #trunc(u8, self.h[i] >> ((24 - 8 * j) as u5)); }
        }
        return out;
    }

    pub fn hash(data: []const u8) [V.out]u8 {
        var h = Self.init();
        h.update(data);
        return h.final();
    }
};

fn rotr32(x: u32, n: u5) u32 {
    return (x >> n) | (x << ((32 - (n as u32)) as u5));
}

fn compress32(h: *[8]u32, block: []const u8) void {
    var w: [64]u32 = undefined;
    for i in [0..16) { w[i] = (block[4 * i] as u32) << 24 | (block[4 * i + 1] as u32) << 16 | (block[4 * i + 2] as u32) << 8 | (block[4 * i + 3] as u32); }
    for i in [16..64) {
        const s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        const s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] +% s0 +% w[i - 7] +% s1;
    }
    var a = h[0];
    var b = h[1];
    var c = h[2];
    var d = h[3];
    var e = h[4];
    var f = h[5];
    var g = h[6];
    var hh = h[7];
    for i in [0..64) {
        const t1 = hh +% (rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)) +% ((e & f) ^ (~e & g)) +% k32[i] +% w[i];
        const t2 = (rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)) +% ((a & b) ^ (a & c) ^ (b & c));
        hh = g;
        g = f;
        f = e;
        e = d +% t1;
        d = c;
        c = b;
        b = a;
        a = t1 +% t2;
    }
    h[0] +%= a;
    h[1] +%= b;
    h[2] +%= c;
    h[3] +%= d;
    h[4] +%= e;
    h[5] +%= f;
    h[6] +%= g;
    h[7] +%= hh;
}

// SHA-384 / SHA-512
pub const Sha64(V: type) = struct {
    pub const digest_len: usize = V.out;
    pub const block_len: usize = 128;

    h: [8]u64 = V.iv,
    buf: [128]u8 = undefined,
    buf_len: usize = 0,
    total: u64 = 0, // 字节数（2^61 以上的长度 SHA-512 也只记低 64 位以内的位数：用不到）

    pub fn init() Self {
        return .{};
    }

    pub fn update(self: *Self, data: []const u8) void {
        var p = data;
        self.total += p.len;
        if (self.buf_len > 0) {
            const n = #min(128 - self.buf_len, p.len);
            mem.copy(self.buf[self.buf_len .. self.buf_len + n], p[0..n]);
            self.buf_len += n;
            p = p[n..];
            if (self.buf_len < 128) return;
            compress64(&self.h, &self.buf);
            self.buf_len = 0;
        }
        while (p.len >= 128) {
            compress64(&self.h, p[0..128]);
            p = p[128..];
        }
        mem.copy(self.buf[0..p.len], p);
        self.buf_len = p.len;
    }

    pub fn final(self: *Self) [V.out]u8 {
        const bits = self.total * 8;
        var pad = #zero([144]u8);
        pad[0] = 0x80;
        const n = if (self.buf_len < 112) 112 - self.buf_len else 240 - self.buf_len;
        // 128 位的长度：高 64 位是 0
        for i in [0..8) { pad[n + 8 + i] = #trunc(u8, bits >> ((56 - 8 * i) as u6)); }
        self.update(pad[0 .. n + 16]);
        var out: [V.out]u8 = undefined;
        for i in [0 .. V.out / 8) {
            for j in [0..8) { out[8 * i + j] = #trunc(u8, self.h[i] >> ((56 - 8 * j) as u6)); }
        }
        return out;
    }

    pub fn hash(data: []const u8) [V.out]u8 {
        var h = Self.init();
        h.update(data);
        return h.final();
    }
};

fn rotr64(x: u64, n: u6) u64 {
    return (x >> n) | (x << ((64 - (n as u32)) as u6));
}

fn compress64(h: *[8]u64, block: []const u8) void {
    var w: [80]u64 = undefined;
    for i in [0..16) {
        var x: u64 = 0;
        for j in [0..8) { x = x << 8 | (block[8 * i + j] as u64); }
        w[i] = x;
    }
    for i in [16..80) {
        const s0 = rotr64(w[i - 15], 1) ^ rotr64(w[i - 15], 8) ^ (w[i - 15] >> 7);
        const s1 = rotr64(w[i - 2], 19) ^ rotr64(w[i - 2], 61) ^ (w[i - 2] >> 6);
        w[i] = w[i - 16] +% s0 +% w[i - 7] +% s1;
    }
    var a = h[0];
    var b = h[1];
    var c = h[2];
    var d = h[3];
    var e = h[4];
    var f = h[5];
    var g = h[6];
    var hh = h[7];
    for i in [0..80) {
        const t1 = hh +% (rotr64(e, 14) ^ rotr64(e, 18) ^ rotr64(e, 41)) +% ((e & f) ^ (~e & g)) +% k64[i] +% w[i];
        const t2 = (rotr64(a, 28) ^ rotr64(a, 34) ^ rotr64(a, 39)) +% ((a & b) ^ (a & c) ^ (b & c));
        hh = g;
        g = f;
        f = e;
        e = d +% t1;
        d = c;
        c = b;
        b = a;
        a = t1 +% t2;
    }
    h[0] +%= a;
    h[1] +%= b;
    h[2] +%= c;
    h[3] +%= d;
    h[4] +%= e;
    h[5] +%= f;
    h[6] +%= g;
    h[7] +%= hh;
}
