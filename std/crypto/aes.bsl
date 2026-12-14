//*
AES-128 / AES-256（FIPS 197）和 AES-GCM（NIST SP 800-38D，TLS 1.3 的 TLS_AES_128_GCM_SHA256 / TLS_AES_256_GCM_SHA384）。
AES 用 #aes_round 这组内建（x86 是 AES-NI，aarch64 是 ARMv8 的加密扩展），GHASH 用无进位乘（#clmul，选成 pclmulqdq / pmull）——都是硬件做、常数时间；
x86-64-v3 的机器（Haswell / Zen 起）、Apple M1 起和 Neoverse 都有，没有的报 panic（不悄悄换成慢的、可能按秘密查表的软件实现）。
计数器模式一次做 8 块（AES 的流水线排满）。

    var tag: [16]u8 = undefined;
    Aes128Gcm.encrypt(ct, &tag, pt, ad, nonce, key);
    try Aes128Gcm.decrypt(pt, ct, tag, ad, nonce, key);    // 标签不对是 error.authentication_failed
*//

import builtin;
import .kdf.{timing_safe_eql};
import .chacha.{AuthenticationError};

const V2 = #Vector(2, u64);
const V4 = #Vector(4, u32);
const V16 = #Vector(16, u8);

fn load_block(b: []const u8) V2 {
    return #bit_cast(V2, #load(V16, b));
}

fn store_block(out: []u8, v: V2) void {
    #store(out, #bit_cast(V16, v));
}

// k ^ (k << 32) ^ (k << 64) ^ (k << 96)（按 32 位的格子往上挪）再异或 t
fn mix_key(prev: V2, t: V4) V2 {
    const z = #zero(V4);
    var k = #bit_cast(V4, prev);
    var s = #shuffle(k, z, .{ 4, 0, 1, 2 });
    k ^= s;
    s = #shuffle(s, z, .{ 4, 0, 1, 2 });
    k ^= s;
    s = #shuffle(s, z, .{ 4, 0, 1, 2 });
    k ^= s;
    return #bit_cast(V2, k ^ t);
}

fn broadcast(v: V2, comptime lane: u32) V4 {
    const x = #bit_cast(V4, v);
    return #shuffle(x, .{ lane, lane, lane, lane });
}

fn require_cpu() void {
    if (builtin.arch == "aarch64") { // ARMv8 的加密扩展：AESE / AESMC 和 PMULL（Apple M1 起、Neoverse 都有）
        if (!#cpu_supports("aes") or !#cpu_supports("pmull")) #panic("std.crypto: AES-GCM needs the ARMv8 AES and PMULL instructions");
    } else if (builtin.arch == "x86_64") {
        if (!#cpu_supports("aes") or !#cpu_supports("pclmul")) #panic("std.crypto: AES-GCM needs the AES-NI and PCLMULQDQ instructions");
    } else {
        #panic("std.crypto: AES-GCM needs AES instructions (x86 AES-NI or the ARMv8 crypto extension); riscv64 (RV64GC) and loongarch64 have none"); // 软件的 AES 还没做
    }
}

// 加密的轮密钥：AES-128 11 个、AES-256 15 个
pub const AesKey = struct {
    rk: [15]V2,
    rounds: u32,

    pub fn init128(key: *const [16]u8) AesKey {
        require_cpu();
        var rk: [15]V2 = undefined;
        rk[0] = load_block(key);
        rk[1] = mix_key(rk[0], broadcast(#aes_keygen_assist(rk[0], 0x01), 3));
        rk[2] = mix_key(rk[1], broadcast(#aes_keygen_assist(rk[1], 0x02), 3));
        rk[3] = mix_key(rk[2], broadcast(#aes_keygen_assist(rk[2], 0x04), 3));
        rk[4] = mix_key(rk[3], broadcast(#aes_keygen_assist(rk[3], 0x08), 3));
        rk[5] = mix_key(rk[4], broadcast(#aes_keygen_assist(rk[4], 0x10), 3));
        rk[6] = mix_key(rk[5], broadcast(#aes_keygen_assist(rk[5], 0x20), 3));
        rk[7] = mix_key(rk[6], broadcast(#aes_keygen_assist(rk[6], 0x40), 3));
        rk[8] = mix_key(rk[7], broadcast(#aes_keygen_assist(rk[7], 0x80), 3));
        rk[9] = mix_key(rk[8], broadcast(#aes_keygen_assist(rk[8], 0x1b), 3));
        rk[10] = mix_key(rk[9], broadcast(#aes_keygen_assist(rk[9], 0x36), 3));
        return .{ .rk, .rounds = 10 };
    }

    pub fn init256(key: *const [32]u8) AesKey {
        require_cpu();
        var rk: [15]V2 = undefined;
        rk[0] = load_block(key[0..16]);
        rk[1] = load_block(key[16..32]);
        rk[2] = mix_key(rk[0], broadcast(#aes_keygen_assist(rk[1], 0x01), 3));
        rk[3] = mix_key(rk[1], broadcast(#aes_keygen_assist(rk[2], 0x00), 2));
        rk[4] = mix_key(rk[2], broadcast(#aes_keygen_assist(rk[3], 0x02), 3));
        rk[5] = mix_key(rk[3], broadcast(#aes_keygen_assist(rk[4], 0x00), 2));
        rk[6] = mix_key(rk[4], broadcast(#aes_keygen_assist(rk[5], 0x04), 3));
        rk[7] = mix_key(rk[5], broadcast(#aes_keygen_assist(rk[6], 0x00), 2));
        rk[8] = mix_key(rk[6], broadcast(#aes_keygen_assist(rk[7], 0x08), 3));
        rk[9] = mix_key(rk[7], broadcast(#aes_keygen_assist(rk[8], 0x00), 2));
        rk[10] = mix_key(rk[8], broadcast(#aes_keygen_assist(rk[9], 0x10), 3));
        rk[11] = mix_key(rk[9], broadcast(#aes_keygen_assist(rk[10], 0x00), 2));
        rk[12] = mix_key(rk[10], broadcast(#aes_keygen_assist(rk[11], 0x20), 3));
        rk[13] = mix_key(rk[11], broadcast(#aes_keygen_assist(rk[12], 0x00), 2));
        rk[14] = mix_key(rk[12], broadcast(#aes_keygen_assist(rk[13], 0x40), 3));
        return .{ .rk, .rounds = 14 };
    }

    pub fn encrypt_block(self: *const AesKey, block: V2) V2 {
        var s = block ^ self.rk[0];
        for (1..self.rounds) |i| s = #aes_round(s, self.rk[i]);
        return #aes_last_round(s, self.rk[self.rounds]);
    }

    // 8 块一起（互不依赖，AES 单元的流水线能排满）
    fn encrypt8(self: *const AesKey, blocks: *[8]V2) void {
        for (0..8) |j| blocks[j] ^= self.rk[0];
        for (1..self.rounds) |i| {
            const k = self.rk[i];
            for (0..8) |j| blocks[j] = #aes_round(blocks[j], k);
        }
        const last = self.rk[self.rounds];
        for (0..8) |j| blocks[j] = #aes_last_round(blocks[j], last);
    }
};

// ---------------------------------------------------------------- GHASH

// GCM 的块按位倒过来就是 GF(2^128) 里普通的多项式（第 i 位是 x^i 的系数）：大端读、整个按位反转
fn to_poly(b: []const u8) u128 {
    var x: u128 = 0;
    for (0..16) |i| x = x << 8 | (b[i] as u128);
    return #bit_reverse(x);
}

fn from_poly(out: []u8, p: u128) void {
    const x = #bit_reverse(p);
    for (0..16) |i| out[i] = #trunc(u8, x >> ((120 - 8 * i) as u7));
}

fn clmul64(a: u64, b: u64) u128 {
    return #clmul(a as u128, b as u128);
}

// a·b mod x^128 + x^7 + x^2 + x + 1：Karatsuba 三次 64 × 64 的无进位乘，高 128 位按 x^128 = x^7 + x^2 + x + 1 折回来
fn gf_mul(a: u128, b: u128) u128 {
    const a0 = #trunc(u64, a);
    const a1 = #trunc(u64, a >> 64);
    const b0 = #trunc(u64, b);
    const b1 = #trunc(u64, b >> 64);
    var lo = clmul64(a0, b0);
    var hi = clmul64(a1, b1);
    const mid = clmul64(a0 ^ a1, b0 ^ b1) ^ lo ^ hi;
    lo ^= mid << 64;
    hi ^= mid >> 64;
    const t0 = clmul64(#trunc(u64, hi), 0x87);
    const t1 = clmul64(#trunc(u64, hi >> 64), 0x87);
    const over = #trunc(u64, t1 >> 64); // 超出 128 位的最多 7 位，再折一次
    return lo ^ t0 ^ (t1 << 64) ^ clmul64(over, 0x87);
}

const Ghash = struct {
    h: u128,
    y: u128 = 0,

    // 一段数据（最后不满 16 字节的补 0）
    fn update(self: *Ghash, data: []const u8) void {
        var p = data;
        while (p.len >= 16) {
            self.y = gf_mul(self.y ^ to_poly(p[0..16]), self.h);
            p = p[16..];
        }
        if (p.len > 0) {
            var last = #zero([16]u8);
            for (0..p.len) |i| last[i] = p[i];
            self.y = gf_mul(self.y ^ to_poly(&last), self.h);
        }
    }
};

// ---------------------------------------------------------------- GCM

pub const Aes128Gcm = AesGcm(Key128);
pub const Aes256Gcm = AesGcm(Key256);

const Key128 = struct {
    pub const len: usize = 16;
    pub fn schedule(k: *const [16]u8) AesKey {
        return AesKey.init128(k);
    }
};

const Key256 = struct {
    pub const len: usize = 32;
    pub fn schedule(k: *const [32]u8) AesKey {
        return AesKey.init256(k);
    }
};

pub const AesGcm(K: type) = struct {
    pub const key_len: usize = K.len;
    pub const nonce_len: usize = 12;
    pub const tag_len: usize = 16;

    // 计数器模式：out = in 异或 E(J0 + 1)、E(J0 + 2)……（计数器是最后 32 位，大端）
    fn ctr(aes: *const AesKey, out: []u8, in: []const u8, nonce: [12]u8) void {
        var counter: u32 = 2;
        var block: [16]u8 = undefined;
        for (0..12) |i| block[i] = nonce[i];
        var i: usize = 0;
        var ks: [8]V2 = undefined;
        while (i < in.len) {
            for (0..8) |j| {
                const c = counter +% (j as u32);
                block[12] = #trunc(u8, c >> 24);
                block[13] = #trunc(u8, c >> 16);
                block[14] = #trunc(u8, c >> 8);
                block[15] = #trunc(u8, c);
                ks[j] = load_block(&block);
            }
            aes.encrypt8(&ks);
            counter +%= 8;
            var stream: [128]u8 = undefined;
            for (0..8) |j| store_block(stream[16 * j .. 16 * j + 16], ks[j]);
            const n = #min(128, in.len - i);
            for (0..n) |k| out[i + k] = in[i + k] ^ stream[k];
            i += n;
        }
    }

    fn tag_of(aes: *const AesKey, ct: []const u8, ad: []const u8, nonce: [12]u8) [16]u8 {
        var hb: [16]u8 = undefined;
        store_block(&hb, aes.encrypt_block(#zero(V2)));
        var g = Ghash{ .h = to_poly(&hb) };
        g.update(ad);
        g.update(ct);
        var lens: [16]u8 = undefined;
        const abits = (ad.len as u64) * 8;
        const cbits = (ct.len as u64) * 8;
        for (0..8) |i| {
            lens[i] = #trunc(u8, abits >> ((56 - 8 * i) as u6));
            lens[8 + i] = #trunc(u8, cbits >> ((56 - 8 * i) as u6));
        }
        g.update(&lens);
        var j0: [16]u8 = undefined;
        for (0..12) |i| j0[i] = nonce[i];
        j0[12] = 0;
        j0[13] = 0;
        j0[14] = 0;
        j0[15] = 1;
        var s: [16]u8 = undefined;
        from_poly(&s, g.y);
        var ek: [16]u8 = undefined;
        store_block(&ek, aes.encrypt_block(load_block(&j0)));
        var tag: [16]u8 = undefined;
        for (0..16) |i| tag[i] = s[i] ^ ek[i];
        return tag;
    }

    pub fn encrypt(ct: []u8, tag: *[16]u8, pt: []const u8, ad: []const u8, nonce: [12]u8, key: [K.len]u8) void {
        const aes = K.schedule(&key);
        ctr(&aes, ct, pt, nonce);
        tag.* = tag_of(&aes, ct, ad, nonce);
    }

    // 先验标签再解密：标签不对时 pt 一个字节都不写
    pub fn decrypt(pt: []u8, ct: []const u8, tag: [16]u8, ad: []const u8, nonce: [12]u8, key: [K.len]u8) AuthenticationError!void {
        const aes = K.schedule(&key);
        const want = tag_of(&aes, ct, ad, nonce);
        if (!timing_safe_eql(&want, &tag)) return error.authentication_failed;
        ctr(&aes, pt, ct, nonce);
    }
};

// ---------------------------------------------------------------- 测试

import std.core.hash;
import .kdf.{unhex};

test "AES：FIPS 197 附录 C 的 AES-128 / AES-256；AES-GCM 和 cryptography（OpenSSL）的结果一样，改一位解不开" {
    var b: [128]u8 = undefined;
    var pt: [16]u8 = undefined;
    _ = unhex(&pt, "00112233445566778899aabbccddeeff");
    var k16: [16]u8 = undefined;
    var k32: [32]u8 = undefined;
    for (0..32) |i| k32[i] = i as u8;
    for (0..16) |i| k16[i] = i as u8;
    var out: [16]u8 = undefined;
    const a128 = AesKey.init128(&k16);
    store_block(&out, a128.encrypt_block(load_block(&pt)));
    try #expect(out[0..] == unhex(&b, "69c4e0d86a7b0430d8cdb78070b4c55a"));
    const a256 = AesKey.init256(&k32);
    store_block(&out, a256.encrypt_block(load_block(&pt)));
    try #expect(out[0..] == unhex(&b, "8ea2b7ca516745bfeafc49904b496089"));
    var key: [16]u8 = undefined;
    for (0..16) |i| key[i] = 0x40 + (i as u8);
    var nonce: [12]u8 = undefined;
    for (0..12) |i| nonce[i] = i as u8;
    var msg: [300]u8 = undefined;
    for (0..300) |i| msg[i] = #trunc(u8, i * 7 + 3);
    var ct: [300]u8 = undefined;
    var tag: [16]u8 = undefined;
    Aes128Gcm.encrypt(&ct, &tag, &msg, "header data", nonce, key);
    try #expect(hash.crc32(&ct) == 2293229081);
    try #expect(tag[0..] == unhex(&b, "b2f5e4dd279aac30731b3ca4e576ae19"));
    var back: [300]u8 = undefined;
    try Aes128Gcm.decrypt(&back, &ct, tag, "header data", nonce, key);
    try #expect(back[0..] == msg[0..]);
    ct[299] ^= 1;
    try #expect(if (Aes128Gcm.decrypt(&back, &ct, tag, "header data", nonce, key)) |_| false else |_| true);
    var key2: [32]u8 = undefined;
    for (0..32) |i| key2[i] = 0x60 + (i as u8);
    Aes256Gcm.encrypt(ct[0..77], &tag, msg[0..77], "", nonce, key2);
    try #expect(ct[0..77] == unhex(&b, "a7b9bdd2ac7f6824301377ee9c25f6bbc6fffb5995fb7e0714ca92d96c09b1fa0ddc32f679102ab086ec75536e434c8bd81cface0fd9f1aab3c458bdd2bc09283e8dd3b88bc4121948ba57907f"));
    try #expect(tag[0..] == unhex(&b, "16933d111ad6c2fa1d8ce52f41149a53"));
    Aes128Gcm.encrypt(ct[0..0], &tag, "", "", nonce, key);
    try #expect(tag[0..] == unhex(&b, "b836462eb1a88e0620986b5d2b3145ef"));
}
