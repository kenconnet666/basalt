//*
ChaCha20、Poly1305 和它们合成的 AEAD（RFC 8439，TLS 1.3 的 TLS_CHACHA20_POLY1305_SHA256 用它）。
Poly1305 照 poly1305-donna 的 64 位写法：130 位的数拆成 44 + 44 + 42 位，乘的时候进 u128；都是常数时间的。

    var tag: [16]u8 = undefined;
    ChaCha20Poly1305.encrypt(ct, &tag, pt, ad, nonce, key);
    try ChaCha20Poly1305.decrypt(pt, ct, tag, ad, nonce, key);   // 标签不对是 error.authentication_failed
*//

import std.core.mem;
import std.core.simd;
import ..kdf.{timing_safe_eql};

// 小端的一个 T（从 b 的开头）
fn le(T: type, b: []const u8) T {
    return mem.int_at(T, b, 0, .little);
}

// 目标的向量放得下几个 u32 就几块一起算；不到 4 个的（没有 SIMD 的）一块块算
const par: usize = #lanes(u32);

// 密钥、计数器、随机数摆成 16 个字
fn initial(key: *const [32]u8, counter: u32, nonce: *const [12]u8) [16]u32 {
    var s: [16]u32 = undefined;
    s[0] = 0x61707865;
    s[1] = 0x3320646e;
    s[2] = 0x79622d32;
    s[3] = 0x6b206574;
    for i in [0..8) { s[4 + i] = le(u32, key[4 * i .. 4 * i + 4]); }
    s[12] = counter;
    for i in [0..3) { s[13 + i] = le(u32, nonce[4 * i .. 4 * i + 4]); }
    return s;
}

// 二十轮，再加上原来的；一格是 u32（一块）或者 u32 的向量（几块并排）
@inline(.always)
fn rounds(T: type, s: *const [16]T) [16]T {
    var x = s.*;
    for _ in [0..10) {
        quarter(T, &x, 0, 4, 8, 12);
        quarter(T, &x, 1, 5, 9, 13);
        quarter(T, &x, 2, 6, 10, 14);
        quarter(T, &x, 3, 7, 11, 15);
        quarter(T, &x, 0, 5, 10, 15);
        quarter(T, &x, 1, 6, 11, 12);
        quarter(T, &x, 2, 7, 8, 13);
        quarter(T, &x, 3, 4, 9, 14);
    }
    for *y, z in &x, s { y.* +%= z; }
    return x;
}

@inline(.always)
fn quarter(T: type, x: *[16]T, a: usize, b: usize, c: usize, d: usize) void {
    x[a] +%= x[b];
    x[d] = #rotl(x[d] ^ x[a], 16);
    x[c] +%= x[d];
    x[b] = #rotl(x[b] ^ x[c], 12);
    x[a] +%= x[b];
    x[d] = #rotl(x[d] ^ x[a], 8);
    x[c] +%= x[d];
    x[b] = #rotl(x[b] ^ x[c], 7);
}

/// 光是流密码：内容和从 counter 起的密钥流异或，加密、解密是同一件事。一段段地喂，长短随便：
///     var s = crypto.ChaCha20.init(key, 0, nonce);
///     s.xor(out, in);
/// 改过的密文照样解得出东西来：自己定格式用 ChaCha20Poly1305
pub const ChaCha20 = struct {
    state: [16]u32,
    block: [16]u32 = undefined, // 算好了的密钥流，用到第 used 个字节
    used: usize = 64,

    pub fn init(key: [32]u8, counter: u32, nonce: [12]u8) ChaCha20 {
        return .{ .state = initial(&key, counter, &nonce) };
    }

    /// out 和 in 可以是同一段
    pub fn xor(self: *ChaCha20, out: []u8, in: []const u8) void {
        var i: usize = 0;
        while (i < in.len) {
            if (self.used == 64) {
                i += self.many(out[i..], in[i..]);
                if (i == in.len) return;
                self.block = rounds(u32, &self.state);
                for *w in &self.block { w.* = mem.le(w.*); }
                self.state[12] +%= 1;
                self.used = 0;
            }
            const n = #min(64 - self.used, in.len - i);
            for x, k, *o in in[i..][0..n], mem.as_bytes(&self.block)[self.used..][0..n], out[i..][0..n] { o.* = x ^ k; }
            self.used += n;
            i += n;
        }
    }

    // par 块并排算，做了多少字节
    fn many(self: *ChaCha20, out: []u8, in: []const u8) usize {
        if (comptime par < 4) return 0;
        if (in.len < 64 * par) return 0;
        const V = #Vector(par, u32);
        const Bytes = #Vector(4 * par, u8);
        var wide: [16]V = undefined;
        for *w, x in &wide, self.state { w.* = #splat(V, x); }
        for l in comptime [0..par) { wide[12][l] +%= l as u32; }
        var i: usize = 0;
        while (in.len - i >= 64 * par) : (i += 64 * par) {
            const x = rounds(V, &wide);
            // 一次转 par 个字：转完第 l 个向量是第 l 块里挨着的 par 个字
            for part in comptime [0 .. 16 / par) {
                const cols = simd.transpose(par, u32, x[part * par ..][0..par].*);
                for v, l in cols, [0..) {
                    const at = i + 64 * l + 4 * par * part;
                    #store(out[at..][0 .. 4 * par], #load(Bytes, in[at..][0 .. 4 * par]) ^ #bit_cast(Bytes, mem.le(v)));
                }
            }
            wide[12] +%= #splat(V, par as u32);
        }
        self.state[12] = wide[12][0];
        return i;
    }
};

/// 一次做完的：out = in 异或从 counter 起的密钥流
pub fn chacha20_xor(out: []u8, in: []const u8, key: [32]u8, counter: u32, nonce: [12]u8) void {
    var s = ChaCha20.init(key, counter, nonce);
    s.xor(out, in);
}

pub const Poly1305 = struct {
    pub const key_len: usize = 32;
    pub const mac_len: usize = 16;

    r: [3]u64,
    h: [3]u64 = .{ 0, 0, 0 },
    pad: [2]u64,
    buf: [16]u8 = undefined,
    buf_len: usize = 0,

    pub fn init(key: *const [32]u8) Poly1305 {
        const t0 = le(u64, key[0..8]);
        const t1 = le(u64, key[8..16]);
        return .{
            .r = .{ t0 & 0xffc0fffffff, ((t0 >> 44) | (t1 << 20)) & 0xfffffc0ffff, (t1 >> 24) & 0x00ffffffc0f },
            .pad = .{ le(u64, key[16..24]), le(u64, key[24..32]) },
        };
    }

    // 一个 16 字节的块；hibit 是 2^128（整块是 1，最后不满的补了 0x01 以后是 0）
    fn block(self: *Poly1305, m: []const u8, hibit: u64) void {
        const r0 = self.r[0] as u128;
        const r1 = self.r[1] as u128;
        const r2 = self.r[2] as u128;
        const s1 = r1 * (5 << 2);
        const s2 = r2 * (5 << 2);
        const t0 = le(u64, m[0..8]);
        const t1 = le(u64, m[8..16]);
        var h0 = self.h[0] + (t0 & 0xfffffffffff);
        var h1 = self.h[1] + (((t0 >> 44) | (t1 << 20)) & 0xfffffffffff);
        var h2 = self.h[2] + (((t1 >> 24) & 0x3ffffffffff) | (hibit << 40));
        const d0 = (h0 as u128) * r0 + (h1 as u128) * s2 + (h2 as u128) * s1;
        var d1 = (h0 as u128) * r1 + (h1 as u128) * r0 + (h2 as u128) * s2;
        var d2 = (h0 as u128) * r2 + (h1 as u128) * r1 + (h2 as u128) * r0;
        var c = #trunc(u64, d0 >> 44);
        h0 = #trunc(u64, d0) & 0xfffffffffff;
        d1 += c;
        c = #trunc(u64, d1 >> 44);
        h1 = #trunc(u64, d1) & 0xfffffffffff;
        d2 += c;
        c = #trunc(u64, d2 >> 42);
        h2 = #trunc(u64, d2) & 0x3ffffffffff;
        h0 += c * 5;
        c = h0 >> 44;
        h0 &= 0xfffffffffff;
        h1 += c;
        self.h = .{ h0, h1, h2 };
    }

    pub fn update(self: *Poly1305, data: []const u8) void {
        var p = data;
        if (self.buf_len > 0) {
            const n = #min(16 - self.buf_len, p.len);
            for i in [0..n) { self.buf[self.buf_len + i] = p[i]; }
            self.buf_len += n;
            p = p[n..];
            if (self.buf_len < 16) return;
            const b = self.buf;
            self.block(&b, 1);
            self.buf_len = 0;
        }
        while (p.len >= 16) {
            self.block(p[0..16], 1);
            p = p[16..];
        }
        for i in [0..p.len) { self.buf[i] = p[i]; }
        self.buf_len = p.len;
    }

    // 补到 16 字节的整数倍（AEAD 里每段后面要补 0）
    fn pad16(self: *Poly1305) void {
        if (self.buf_len == 0) return;
        const zeros = #zero([16]u8);
        self.update(zeros[0 .. 16 - self.buf_len]);
    }

    pub fn final(self: *Poly1305) [16]u8 {
        if (self.buf_len > 0) {
            var last = #zero([16]u8);
            for i in [0..self.buf_len) { last[i] = self.buf[i]; }
            last[self.buf_len] = 1;
            self.block(&last, 0);
        }
        var h0 = self.h[0];
        var h1 = self.h[1];
        var h2 = self.h[2];
        var c = h1 >> 44;
        h1 &= 0xfffffffffff;
        h2 += c;
        c = h2 >> 42;
        h2 &= 0x3ffffffffff;
        h0 += c * 5;
        c = h0 >> 44;
        h0 &= 0xfffffffffff;
        h1 += c;
        c = h1 >> 44;
        h1 &= 0xfffffffffff;
        h2 += c;
        c = h2 >> 42;
        h2 &= 0x3ffffffffff;
        h0 += c * 5;
        c = h0 >> 44;
        h0 &= 0xfffffffffff;
        h1 += c;
        // h - p：没借位（h ≥ p）就用它，不按 h 的值分支
        var g0 = h0 + 5;
        c = g0 >> 44;
        g0 &= 0xfffffffffff;
        var g1 = h1 + c;
        c = g1 >> 44;
        g1 &= 0xfffffffffff;
        var g2 = h2 +% c -% ((1 as u64) << 42);
        const mask = (g2 >> 63) -% 1; // h ≥ p 时全是 1
        g0 &= mask;
        g1 &= mask;
        g2 &= mask;
        const keep = ~mask;
        h0 = (h0 & keep) | g0;
        h1 = (h1 & keep) | g1;
        h2 = (h2 & keep) | g2;
        // 加上 pad，取模 2^128
        const t0 = self.pad[0];
        const t1 = self.pad[1];
        h0 += t0 & 0xfffffffffff;
        c = h0 >> 44;
        h0 &= 0xfffffffffff;
        h1 += (((t0 >> 44) | (t1 << 20)) & 0xfffffffffff) + c;
        c = h1 >> 44;
        h1 &= 0xfffffffffff;
        h2 += ((t1 >> 24) & 0x3ffffffffff) + c;
        h2 &= 0x3ffffffffff;
        var out: [16]u8 = undefined;
        mem.write(u64, out[0..8].ptr, h0 | (h1 << 44), .little);
        mem.write(u64, out[8..16].ptr, (h1 >> 20) | (h2 << 24), .little);
        return out;
    }

    pub fn create(out: *[16]u8, msg: []const u8, key: *const [32]u8) void {
        var p = Poly1305.init(key);
        p.update(msg);
        out.* = p.final();
    }
};

pub const ChaCha20Poly1305 = struct {
    pub const key_len: usize = 32;
    pub const nonce_len: usize = 12;
    pub const tag_len: usize = 16;

    fn tag_of(ct: []const u8, ad: []const u8, nonce: [12]u8, key: [32]u8) [16]u8 {
        var otk = #zero([32]u8); // 第 0 块密钥流的前一半
        chacha20_xor(&otk, &otk, key, 0, nonce);
        var mac = Poly1305.init(&otk);
        mac.update(ad);
        mac.pad16();
        mac.update(ct);
        mac.pad16();
        var lens: [16]u8 = undefined;
        mem.write(u64, lens[0..8].ptr, ad.len, .little);
        mem.write(u64, lens[8..16].ptr, ct.len, .little);
        mac.update(&lens);
        return mac.final();
    }

    // 加密：ct 和 pt 一样长
    pub fn encrypt(ct: []u8, tag: *[16]u8, pt: []const u8, ad: []const u8, nonce: [12]u8, key: [32]u8) void {
        chacha20_xor(ct, pt, key, 1, nonce);
        tag.* = tag_of(ct, ad, nonce, key);
    }

    // 先验标签再解密：标签不对时 pt 一个字节都不写
    pub fn decrypt(pt: []u8, ct: []const u8, tag: [16]u8, ad: []const u8, nonce: [12]u8, key: [32]u8) !void {
        const want = tag_of(ct, ad, nonce, key);
        if (!timing_safe_eql(&want, &tag)) return error.authentication_failed;
        chacha20_xor(pt, ct, key, 1, nonce);
    }
};

// ---------------------------------------------------------------- 测试

import ..kdf.{unhex};

test "ChaCha20-Poly1305：RFC 8439 的例子（2.5.2 的 Poly1305、2.8.2 的 AEAD），标签或者密文改了一位就解不开" {
    var b: [128]u8 = undefined;
    var kb: [32]u8 = undefined;
    var tag: [16]u8 = undefined;
    _ = unhex(&kb, "85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b");
    Poly1305.create(&tag, "Cryptographic Forum Research Group", &kb);
    try #expect(tag[0..] == unhex(&b, "a8061dc1305136c6c22b8baf0c0127a9"));
    var key: [32]u8 = undefined;
    for i in [0..32) { key[i] = 0x80 + (i as u8); }
    var nonce: [12]u8 = undefined;
    _ = unhex(&nonce, "070000004041424344454647");
    var adb: [12]u8 = undefined;
    const ad = unhex(&adb, "50515253c0c1c2c3c4c5c6c7");
    const pt = "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";
    var ct: [pt.len]u8 = undefined;
    ChaCha20Poly1305.encrypt(&ct, &tag, pt, ad, nonce, key);
    try #expect(ct[0..] == unhex(
        &b,
        "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116"
    ));
    try #expect(tag[0..] == unhex(&b, "1ae10b594f09e26a7e902ecbd0600691"));
    var back: [pt.len]u8 = undefined;
    try ChaCha20Poly1305.decrypt(&back, &ct, tag, ad, nonce, key);
    try #expect(back[0..] == pt);
    tag[3] ^= 1;
    try #expect(if (ChaCha20Poly1305.decrypt(&back, &ct, tag, ad, nonce, key)) |_| false else |_| true);
    tag[3] ^= 1;
    ct[50] ^= 0x80;
    try #expect(if (ChaCha20Poly1305.decrypt(&back, &ct, tag, ad, nonce, key)) |_| false else |_| true);
}

test "ChaCha20：并排算的、一块块算的、长短不齐地喂，都一样" {
    const key: [32]u8 = #splat([32]u8, 0x42);
    const nonce: [12]u8 = #splat([12]u8, 7);
    var whole: [3000]u8 = #splat([3000]u8, 0);
    chacha20_xor(&whole, &whole, key, 0xffff_fffe, nonce); // 计数器会绕回去
    for step in ([_]usize{ 1, 63, 64, 65, 300, 1100 }) {
        var got: [3000]u8 = #splat([3000]u8, 0);
        var s = ChaCha20.init(key, 0xffff_fffe, nonce);
        var at: usize = 0;
        while (at < got.len) { const n = #min(step, got.len - at); s.xor(got[at..][0..n], got[at..][0..n]); at += n; }
        try #expect(got[0..].eql(&whole));
    }
}
