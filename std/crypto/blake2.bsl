//*
BLAKE2b（64 位的字，输出 1～64 字节）和 BLAKE2s（32 位的字，输出 1～32 字节）（RFC 7693）：可以带密钥（当 MAC 用）。

    const d = Blake2b512.hash("abc");
    var h = Blake2b.init(32, key);     // 32 字节的输出、带密钥
    h.update(msg);
    var out: [32]u8 = undefined;
    h.final(&out);
*//

const sigma = [10][16]u8{
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    .{ 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3 },
    .{ 11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4 },
    .{ 7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8 },
    .{ 9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13 },
    .{ 2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9 },
    .{ 12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11 },
    .{ 13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10 },
    .{ 6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5 },
    .{ 10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0 },
};

// 一族的参数：字（u64 / u32）、块长、轮数、G 里的转动位数、初值
const P64 = struct {
    pub const W = u64;
    pub const block: usize = 128;
    pub const max_out: usize = 64;
    pub const rounds: usize = 12;
    pub const r1: u64 = 32;
    pub const r2: u64 = 24;
    pub const r3: u64 = 16;
    pub const r4: u64 = 63;
    pub const iv = [8]u64{ 0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179 };
};

const P32 = struct {
    pub const W = u32;
    pub const block: usize = 64;
    pub const max_out: usize = 32;
    pub const rounds: usize = 10;
    pub const r1: u32 = 16;
    pub const r2: u32 = 12;
    pub const r3: u32 = 8;
    pub const r4: u32 = 7;
    pub const iv = [8]u32{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
};

pub const Blake2b = Blake2(P64);
pub const Blake2s = Blake2(P32);

pub const Blake2(P: type) = struct {
    pub const block_len: usize = P.block;

    h: [8]P.W,
    buf: [P.block]u8 = undefined,
    buf_len: usize = 0,
    t: u128 = 0, // 已经压了的字节数
    out_len: usize,

    // 输出 out_len 个字节（1～max_out），key 最多 max_out 个字节（空的就是不带密钥）
    pub fn init(out_len: usize, key: []const u8) Self {
        var self: Self = .{ .h = P.iv, .out_len };
        self.h[0] ^= 0x01010000 ^ ((key.len as P.W) << 8) ^ (out_len as P.W);
        if (key.len > 0) {
            var block = #zero([P.block]u8);
            for i in [0..key.len) { block[i] = key[i]; }
            self.update(&block);
        }
        return self;
    }

    pub fn update(self: *Self, data: []const u8) void {
        for b in data {
            // 最后一块要留到 final（最后一块的标志不一样）：满了、又来了字节才压
            if (self.buf_len == P.block) {
                self.t += P.block;
                self.compress(false);
                self.buf_len = 0;
            }
            self.buf[self.buf_len] = b;
            self.buf_len += 1;
        }
    }

    pub fn final(self: *Self, out: []u8) void {
        self.t += self.buf_len;
        for i in [self.buf_len..P.block) { self.buf[i] = 0; }
        self.compress(true);
        const wb: usize = #bits(P.W) / 8;
        for i in [0..self.out_len) { out[i] = #trunc(u8, self.h[i / wb] >> ((8 * (i % wb)) as u6)); }
    }

    fn compress(self: *Self, last: bool) void {
        const wb: usize = #bits(P.W) / 8;
        var m: [16]P.W = undefined;
        for i in [0..16) {
            var x: P.W = 0;
            for j in [0..wb) { x |= (self.buf[i * wb + j] as P.W) << ((8 * j) as u6); }
            m[i] = x;
        }
        var v: [16]P.W = undefined;
        for i in [0..8) {
            v[i] = self.h[i];
            v[i + 8] = P.iv[i];
        }
        v[12] ^= #trunc(P.W, self.t);
        v[13] ^= #trunc(P.W, self.t >> (#bits(P.W) as u7));
        if (last) v[14] = ~v[14];
        for r in [0..P.rounds) {
            const s = sigma[r % 10];
            g(&v, 0, 4, 8, 12, m[s[0]], m[s[1]]);
            g(&v, 1, 5, 9, 13, m[s[2]], m[s[3]]);
            g(&v, 2, 6, 10, 14, m[s[4]], m[s[5]]);
            g(&v, 3, 7, 11, 15, m[s[6]], m[s[7]]);
            g(&v, 0, 5, 10, 15, m[s[8]], m[s[9]]);
            g(&v, 1, 6, 11, 12, m[s[10]], m[s[11]]);
            g(&v, 2, 7, 8, 13, m[s[12]], m[s[13]]);
            g(&v, 3, 4, 9, 14, m[s[14]], m[s[15]]);
        }
        for i in [0..8) { self.h[i] ^= v[i] ^ v[i + 8]; }
    }

    fn g(v: *[16]P.W, a: usize, b: usize, c: usize, d: usize, x: P.W, y: P.W) void {
        v[a] = v[a] +% v[b] +% x;
        v[d] = #rotr(v[d] ^ v[a], P.r1);
        v[c] = v[c] +% v[d];
        v[b] = #rotr(v[b] ^ v[c], P.r2);
        v[a] = v[a] +% v[b] +% y;
        v[d] = #rotr(v[d] ^ v[a], P.r3);
        v[c] = v[c] +% v[d];
        v[b] = #rotr(v[b] ^ v[c], P.r4);
    }
};

// 常用的定长、不带密钥的：BLAKE2b-512、BLAKE2s-256
pub const Blake2b512 = struct {
    pub const digest_len: usize = 64;
    pub const block_len: usize = 128;

    inner: Blake2b,

    pub fn init() Blake2b512 {
        return .{ .inner = Blake2b.init(64, "") };
    }

    pub fn update(self: *Blake2b512, data: []const u8) void {
        self.inner.update(data);
    }

    pub fn final(self: *Blake2b512) [64]u8 {
        var out: [64]u8 = undefined;
        self.inner.final(&out);
        return out;
    }

    pub fn hash(data: []const u8) [64]u8 {
        var h = Blake2b512.init();
        h.update(data);
        return h.final();
    }
};

pub const Blake2s256 = struct {
    pub const digest_len: usize = 32;
    pub const block_len: usize = 64;

    inner: Blake2s,

    pub fn init() Blake2s256 {
        return .{ .inner = Blake2s.init(32, "") };
    }

    pub fn update(self: *Blake2s256, data: []const u8) void {
        self.inner.update(data);
    }

    pub fn final(self: *Blake2s256) [32]u8 {
        var out: [32]u8 = undefined;
        self.inner.final(&out);
        return out;
    }

    pub fn hash(data: []const u8) [32]u8 {
        var h = Blake2s256.init();
        h.update(data);
        return h.final();
    }
};

// ---------------------------------------------------------------- 测试

import .kdf.{unhex};

test "BLAKE2b / BLAKE2s：和 hashlib 一样（定长的、带密钥的短输出）" {
    var b: [128]u8 = undefined;
    const d1 = Blake2b512.hash("abc");
    #expect(d1[0..] == unhex(&b, "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923")) catch |err| return err;
    const d2 = Blake2s256.hash("abc");
    #expect(d2[0..] == unhex(&b, "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982")) catch |err| return err;
    var h = Blake2b.init(20, "key");
    h.update("abc");
    var out: [20]u8 = undefined;
    h.final(&out);
    #expect(out[0..] == unhex(&b, "63c5e9d2e167991e7fca9fe84b4afcb2fab7cc99")) catch |err| return err;
}
