//*
SHA-1（FIPS 180-4）：只给协议里规定要用它、又不靠它防伪造的地方（WebSocket 握手的 Sec-WebSocket-Accept、Git 的对象名）。
碰撞已经能造出来（SHAttered，2017）：签名、证书、MAC 都不要用它。

    const d = Sha1.hash("abc");    // [20]u8
*//

import std.core.mem;

pub const Sha1 = struct {
    pub const digest_len: usize = 20;
    pub const block_len: usize = 64;

    h: [5]u32 = .{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 },
    buf: [64]u8 = undefined,
    buf_len: usize = 0,
    total: u64 = 0,

    pub fn init() Sha1 {
        return .{};
    }

    pub fn update(self: *Sha1, data: []const u8) void {
        var p = data;
        self.total += p.len;
        if (self.buf_len > 0) {
            const n = #min(64 - self.buf_len, p.len);
            mem.copy(self.buf[self.buf_len .. self.buf_len + n], p[0..n]);
            self.buf_len += n;
            p = p[n..];
            if (self.buf_len < 64) return;
            compress(&self.h, &self.buf);
            self.buf_len = 0;
        }
        while (p.len >= 64) {
            compress(&self.h, p[0..64]);
            p = p[64..];
        }
        mem.copy(self.buf[0..p.len], p);
        self.buf_len = p.len;
    }

    pub fn final(self: *Sha1) [20]u8 {
        const bits = self.total * 8;
        var pad = #zero([72]u8);
        pad[0] = 0x80;
        const n = if (self.buf_len < 56) 56 - self.buf_len else 120 - self.buf_len;
        for i in [0..8) { pad[n + i] = #trunc(u8, bits >> ((56 - 8 * i) as u6)); }
        self.update(pad[0 .. n + 8]);
        var out: [20]u8 = undefined;
        for i in [0..5) {
            for j in [0..4) { out[4 * i + j] = #trunc(u8, self.h[i] >> ((24 - 8 * j) as u5)); }
        }
        return out;
    }

    pub fn hash(data: []const u8) [20]u8 {
        var h = Sha1.init();
        h.update(data);
        return h.final();
    }
};

fn compress(h: *[5]u32, block: []const u8) void {
    var w: [80]u32 = undefined;
    for i in [0..16) { w[i] = (block[4 * i] as u32) << 24 | (block[4 * i + 1] as u32) << 16 | (block[4 * i + 2] as u32) << 8 | (block[4 * i + 3] as u32); }
    for i in [16..80) { w[i] = #rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1); }
    var a = h[0];
    var b = h[1];
    var c = h[2];
    var d = h[3];
    var e = h[4];
    for i in [0..80) {
        var f: u32 = 0;
        var k: u32 = 0;
        if (i < 20) {
            f = (b & c) | (~b & d);
            k = 0x5a827999;
        } else if (i < 40) {
            f = b ^ c ^ d;
            k = 0x6ed9eba1;
        } else if (i < 60) {
            f = (b & c) | (b & d) | (c & d);
            k = 0x8f1bbcdc;
        } else {
            f = b ^ c ^ d;
            k = 0xca62c1d6;
        }
        const t = #rotl(a, 5) +% f +% e +% k +% w[i];
        e = d;
        d = c;
        c = #rotl(b, 30);
        b = a;
        a = t;
    }
    h[0] +%= a;
    h[1] +%= b;
    h[2] +%= c;
    h[3] +%= d;
    h[4] +%= e;
}

test "SHA-1：FIPS 180 的例子（abc、448 位、一百万个 a）" {
    const want_abc = [_]u8{ 0xa9, 0x99, 0x3e, 0x36, 0x47, 0x06, 0x81, 0x6a, 0xba, 0x3e, 0x25, 0x71, 0x78, 0x50, 0xc2, 0x6c, 0x9c, 0xd0, 0xd8, 0x9d };
    const d1 = Sha1.hash("abc");
    #expect(d1[0..] == want_abc[0..]) catch |err| return err;
    const want_448 = [_]u8{ 0x84, 0x98, 0x3e, 0x44, 0x1c, 0x3b, 0xd2, 0x6e, 0xba, 0xae, 0x4a, 0xa1, 0xf9, 0x51, 0x29, 0xe5, 0xe5, 0x46, 0x70, 0xf1 };
    const d2 = Sha1.hash("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq");
    #expect(d2[0..] == want_448[0..]) catch |err| return err;
    var h = Sha1.init();
    var chunk: [1000]u8 = undefined;
    for *c in &chunk { c.* = 'a'; }
    for _ in [0..1000) { h.update(&chunk); }
    const want_m = [_]u8{ 0x34, 0xaa, 0x97, 0x3c, 0xd4, 0xc4, 0xda, 0xa4, 0xf6, 0x1e, 0xeb, 0x2b, 0xdb, 0xad, 0x27, 0x31, 0x65, 0x34, 0x01, 0x6f };
    const d3 = h.final();
    #expect(d3[0..] == want_m[0..]) catch |err| return err;
}
