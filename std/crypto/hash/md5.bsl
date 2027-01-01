//*
MD5（RFC 1321）：只给协议里规定要用它、又不靠它防伪造的地方（PostgreSQL 的 md5 密码认证）。
碰撞早就能造出来：签名、证书、MAC、存密码都不要用它。

    const d = Md5.hash("abc");    // [16]u8
*//

import .blocks.{absorb};

pub const Md5 = struct {
    pub const digest_len: usize = 16;
    pub const block_len: usize = 64;

    h: [4]u32 = .{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476 },
    buf: [64]u8 = undefined,
    buf_len: usize = 0,
    total: u64 = 0,

    pub fn init() Md5 {
        return .{};
    }

    pub fn update(self: *Md5, data: []const u8) void {
        self.total += data.len;
        absorb([4]u32, &self.h, &self.buf, &self.buf_len, data, compress);
    }

    // 填充同 SHA-1，只是长度（位数）写成小端
    pub fn final(self: *Md5) [16]u8 {
        const bits = self.total * 8;
        var pad = #zero([72]u8);
        pad[0] = 0x80;
        const n = if (self.buf_len < 56) 56 - self.buf_len else 120 - self.buf_len;
        for i in [0..8) { pad[n + i] = #trunc(u8, bits >> ((8 * i) as u6)); }
        self.update(pad[0 .. n + 8]);
        var out: [16]u8 = undefined;
        for i in [0..4) {
            for j in [0..4) { out[4 * i + j] = #trunc(u8, self.h[i] >> ((8 * j) as u5)); }
        }
        return out;
    }

    pub fn hash(data: []const u8) [16]u8 {
        var h = Md5.init();
        h.update(data);
        return h.final();
    }
};

// 每一轮的位移量
const shifts = [64]u5{
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
};

// K[i] = floor(2^32 × |sin(i + 1)|)，RFC 1321 的表
const k = [64]u32{
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
};

fn compress(h: *[4]u32, blocks: []const u8) void {
    for i in [0 .. blocks.len / 64) { one(h, blocks[i * 64 ..][0..64]); }
}

fn one(h: *[4]u32, block: []const u8) void {
    var m: [16]u32 = undefined;
    for i in [0..16) {
        m[i] = (block[4 * i] as u32)
            | (block[4 * i + 1] as u32) << 8
            | (block[4 * i + 2] as u32) << 16
            | (block[4 * i + 3] as u32) << 24;
    }
    var a = h[0];
    var b = h[1];
    var c = h[2];
    var d = h[3];
    for i in [0..64) {
        var f: u32 = 0;
        var g: usize = 0;
        if (i < 16) {
            f = (b & c) | (~b & d);
            g = i;
        } else if (i < 32) {
            f = (d & b) | (~d & c);
            g = (5 * i + 1) % 16;
        } else if (i < 48) {
            f = b ^ c ^ d;
            g = (3 * i + 5) % 16;
        } else {
            f = c ^ (b | ~d);
            g = (7 * i) % 16;
        }
        const t = d;
        d = c;
        c = b;
        b = b +% #rotl(a +% f +% k[i] +% m[g], shifts[i]);
        a = t;
    }
    h[0] +%= a;
    h[1] +%= b;
    h[2] +%= c;
    h[3] +%= d;
}

test "MD5：RFC 1321 的例子（空串、abc、字母表、八十位数字）" {
    const e = Md5.hash("");
    const w_e = [_]u8{ 0xd4, 0x1d, 0x8c, 0xd9, 0x8f, 0x00, 0xb2, 0x04, 0xe9, 0x80, 0x09, 0x98, 0xec, 0xf8, 0x42, 0x7e };
    try #expect(e[0..] == w_e[0..]);
    const a = Md5.hash("abc");
    const w_a = [_]u8{ 0x90, 0x01, 0x50, 0x98, 0x3c, 0xd2, 0x4f, 0xb0, 0xd6, 0x96, 0x3f, 0x7d, 0x28, 0xe1, 0x7f, 0x72 };
    try #expect(a[0..] == w_a[0..]);
    const z = Md5.hash("abcdefghijklmnopqrstuvwxyz");
    const w_z = [_]u8{ 0xc3, 0xfc, 0xd3, 0xd7, 0x61, 0x92, 0xe4, 0x00, 0x7d, 0xfb, 0x49, 0x6c, 0xca, 0x67, 0xe1, 0x3b };
    try #expect(z[0..] == w_z[0..]);
    const n = Md5.hash("12345678901234567890123456789012345678901234567890123456789012345678901234567890");
    const w_n = [_]u8{ 0x57, 0xed, 0xf4, 0xa2, 0x2b, 0xe3, 0xc9, 0x55, 0xac, 0x49, 0xda, 0x2e, 0x21, 0x07, 0xb6, 0x7a };
    try #expect(n[0..] == w_n[0..]);
}
