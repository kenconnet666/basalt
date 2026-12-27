//*
AES-128 / AES-256（FIPS 197）和 AES-GCM（NIST SP 800-38D，TLS 1.3 的 TLS_AES_128_GCM_SHA256 / TLS_AES_256_GCM_SHA384）。
AES 用 #aes_round 这组内建（x86 是 AES-NI，aarch64 是 ARMv8 的加密扩展），GHASH 用无进位乘（#clmul，选成 pclmulqdq / pmull）——都是硬件做、常数时间；
x86-64-v3 的机器（Haswell / Zen 起）、Apple M1 起和 Neoverse 都有，没有的报 panic（不悄悄换成慢的、可能按秘密查表的软件实现）。
计数器模式一次做 8 块（AES 的流水线排满）。

    var tag: [16]u8 = undefined;
    Aes128Gcm.encrypt(ct, &tag, pt, ad, nonce, key);
    try Aes128Gcm.decrypt(pt, ct, tag, ad, nonce, key);    // 标签不对是 error.authentication_failed
*//

import std.core.mem;
import ..kdf.{timing_safe_eql};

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

// 按架构查有没有 AES 的指令：aes_cpu.x86_64.bsl（AES-NI、PCLMULQDQ）、aes_cpu.aarch64.bsl（ARMv8 的加密扩展）、
// aes_cpu.bsl（别的架构：还没有软件的 AES）。没有的架构编译期就知道（aes_hw）：调用处 `if (!aes_hw) no_aes();` 后面用 AES 内建的不查、不生成
fn require_cpu() void {
    aes_require_cpu();
}

fn no_aes() noreturn {
    aes_require_cpu();
    unreachable;
}

// 加密的轮密钥：AES-128 11 个、AES-256 15 个
pub const AesKey = struct {
    rk: [15]V2,
    rounds: u32,

    pub fn init128(key: *const [16]u8) AesKey {
        if (!aes_hw) no_aes();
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
        if (!aes_hw) no_aes();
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
        if (!aes_hw) no_aes();
        var s = block ^ self.rk[0];
        for i in [1..self.rounds) { s = #aes_round(s, self.rk[i]); }
        return #aes_last_round(s, self.rk[self.rounds]);
    }

    // 8 块一起（互不依赖，AES 单元的流水线能排满）
    @target(aes_features)
    @inline(.always)
    fn encrypt8(self: *const AesKey, blocks: *[8]V2) void {
        if (!aes_hw) no_aes();
        for j in [0..8) { blocks[j] ^= self.rk[0]; }
        for i in [1..self.rounds) {
            const k = self.rk[i];
            for j in [0..8) { blocks[j] = #aes_round(blocks[j], k); }
        }
        const last = self.rk[self.rounds];
        for j in [0..8) { blocks[j] = #aes_last_round(blocks[j], last); }
    }
};

// ---------------------------------------------------------------- GHASH

// GCM 的块里位是反着编号的。照 RFC 8452 附录 A 换成 POLYVAL 算：块按大端读成一个数就行、不用按位倒；密钥先乘一次 x。
// 域是模 x^128 + x^127 + x^126 + x^121 + 1，乘一次还带着一个 x^-128（同 Montgomery），约起来只要两次 64 位的无进位乘
const poly: u64 = 0xc200000000000000;

@target(aes_features)
@inline(.always)
fn clmul64(a: u64, b: u64) u128 {
    return #clmul(a as u128, b as u128);
}

// 十六个字节按大端读成一个数（用到 AES 指令的机器都是小端）
@inline(.always)
fn big(b: []const u8) u128 {
    return #byte_swap(#bit_cast(u128, #load(V16, b)));
}

// 还没约的乘积：几块的能先异或起来，最后一起约
const Product = struct {
    lo: u128 = 0,
    mid: u128 = 0,
    hi: u128 = 0,

    // Karatsuba：三次 64 × 64 的乘
    @target(aes_features)
    @inline(.always)
    fn add(self: *Product, a: u128, b: u128) void {
        const a0 = #trunc(u64, a);
        const a1 = #trunc(u64, a >> 64);
        const b0 = #trunc(u64, b);
        const b1 = #trunc(u64, b >> 64);
        self.lo ^= clmul64(a0, b0);
        self.hi ^= clmul64(a1, b1);
        self.mid ^= clmul64(a0 ^ a1, b0 ^ b1);
    }

    @target(aes_features)
    @inline(.always)
    fn reduce(self: *const Product) u128 {
        const mid = self.mid ^ self.lo ^ self.hi;
        var lo = self.lo ^ mid << 64;
        for _ in [0..2) { lo = (lo << 64 | lo >> 64) ^ clmul64(#trunc(u64, lo), poly); }
        return self.hi ^ mid >> 64 ^ lo;
    }
};

const Ghash = struct {
    h: [8]u128, // 密钥的一次方到八次方
    y: u128 = 0,

    @target(aes_features)
    fn init(key: *const [16]u8) Ghash {
        const k = big(key);
        var out = Ghash{ .h = undefined };
        out.h[0] = k << 1 ^ (if (k >> 127 != 0) poly as u128 << 64 | 1 else 0);
        for i in [1..8) {
            var p = Product{};
            p.add(out.h[i - 1], out.h[0]);
            out.h[i] = p.reduce();
        }
        return out;
    }

    // 一段数据（最后不满 16 字节的补 0）。八块一起：y·h^8 + x1·h^7…，乘积加在一起约一次
    @target(aes_features)
    fn update(self: *Ghash, data: []const u8) void {
        var p = data;
        while (p.len >= 128) {
            var sum = Product{};
            for i in [0..8) {
                const x = big(p[i * 16 ..]);
                sum.add(if (i == 0) x ^ self.y else x, self.h[7 - i]);
            }
            self.y = sum.reduce();
            p = p[128..];
        }
        while (p.len > 0) {
            var block = #zero([16]u8);
            const n = #min(p.len, 16);
            mem.copy(&block, p[0..n]);
            var one = Product{};
            one.add(self.y ^ big(&block), self.h[0]);
            self.y = one.reduce();
            p = p[n..];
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
    @target(aes_features)
    fn ctr(aes: *const AesKey, out: []u8, in: []const u8, nonce: [12]u8) void {
        var first = #zero([16]u8);
        mem.copy(&first, &nonce);
        const base = load_block(&first);
        var counter: u32 = 2;
        var i: usize = 0;
        var ks: [8]V2 = undefined;
        while (i < in.len) : (i += 128) {
            for *k, j in &ks, [0 as u32 ..) { k.* = base | V2{ 0, mem.be(counter +% j) as u64 << 32 }; }
            aes.encrypt8(&ks);
            counter +%= 8;
            if (i + 128 <= in.len) {
                for k, j in ks, [0..) {
                    store_block(out[i + 16 * j ..][0..16], load_block(in[i + 16 * j ..][0..16]) ^ k);
                }
                continue;
            }
            var stream: [128]u8 = undefined;
            for k, j in ks, [0..) { store_block(stream[16 * j ..][0..16], k); }
            for x, y, *o in in[i..], stream[0 .. in.len - i], out[i..in.len] { o.* = x ^ y; }
        }
    }

    fn tag_of(aes: *const AesKey, ct: []const u8, ad: []const u8, nonce: [12]u8) [16]u8 {
        var hb: [16]u8 = undefined;
        store_block(&hb, aes.encrypt_block(#zero(V2)));
        var g = Ghash.init(&hb);
        g.update(ad);
        g.update(ct);
        var lens: [16]u8 = undefined;
        const abits = (ad.len as u64) * 8;
        const cbits = (ct.len as u64) * 8;
        for i in [0..8) {
            lens[i] = #trunc(u8, abits >> ((56 - 8 * i) as u6));
            lens[8 + i] = #trunc(u8, cbits >> ((56 - 8 * i) as u6));
        }
        g.update(&lens);
        var j0: [16]u8 = undefined;
        for i in [0..12) { j0[i] = nonce[i]; }
        j0[12] = 0;
        j0[13] = 0;
        j0[14] = 0;
        j0[15] = 1;
        var s: [16]u8 = undefined;
        mem.write(u128, &s, g.y, .big);
        var ek: [16]u8 = undefined;
        store_block(&ek, aes.encrypt_block(load_block(&j0)));
        var tag: [16]u8 = undefined;
        for i in [0..16) { tag[i] = s[i] ^ ek[i]; }
        return tag;
    }

    pub fn encrypt(ct: []u8, tag: *[16]u8, pt: []const u8, ad: []const u8, nonce: [12]u8, key: [K.len]u8) void {
        const aes = K.schedule(&key);
        ctr(&aes, ct, pt, nonce);
        tag.* = tag_of(&aes, ct, ad, nonce);
    }

    // 先验标签再解密：标签不对时 pt 一个字节都不写
    pub fn decrypt(pt: []u8, ct: []const u8, tag: [16]u8, ad: []const u8, nonce: [12]u8, key: [K.len]u8) !void {
        const aes = K.schedule(&key);
        const want = tag_of(&aes, ct, ad, nonce);
        if (!timing_safe_eql(&want, &tag)) return error.authentication_failed;
        ctr(&aes, pt, ct, nonce);
    }
};

// ---------------------------------------------------------------- 测试

import std.core.hash;
import ..kdf.{unhex};

test "AES：FIPS 197 附录 C 的 AES-128 / AES-256；AES-GCM 和 cryptography（OpenSSL）的结果一样，改一位解不开" {
    var b: [128]u8 = undefined;
    var pt: [16]u8 = undefined;
    _ = unhex(&pt, "00112233445566778899aabbccddeeff");
    var k16: [16]u8 = undefined;
    var k32: [32]u8 = undefined;
    for i in [0..32) { k32[i] = i as u8; }
    for i in [0..16) { k16[i] = i as u8; }
    var out: [16]u8 = undefined;
    const a128 = AesKey.init128(&k16);
    store_block(&out, a128.encrypt_block(load_block(&pt)));
    try #expect(out[0..] == unhex(&b, "69c4e0d86a7b0430d8cdb78070b4c55a"));
    const a256 = AesKey.init256(&k32);
    store_block(&out, a256.encrypt_block(load_block(&pt)));
    try #expect(out[0..] == unhex(&b, "8ea2b7ca516745bfeafc49904b496089"));
    var key: [16]u8 = undefined;
    for i in [0..16) { key[i] = 0x40 + (i as u8); }
    var nonce: [12]u8 = undefined;
    for i in [0..12) { nonce[i] = i as u8; }
    var msg: [300]u8 = undefined;
    for i in [0..300) { msg[i] = #trunc(u8, i * 7 + 3); }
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
    for i in [0..32) { key2[i] = 0x60 + (i as u8); }
    Aes256Gcm.encrypt(ct[0..77], &tag, msg[0..77], "", nonce, key2);
    try #expect(ct[0..77] == unhex(
        &b,
        "a7b9bdd2ac7f6824301377ee9c25f6bbc6fffb5995fb7e0714ca92d96c09b1fa0ddc32f679102ab086ec75536e434c8bd81cface0fd9f1aab3c458bdd2bc09283e8dd3b88bc4121948ba57907f"
    ));
    try #expect(tag[0..] == unhex(&b, "16933d111ad6c2fa1d8ce52f41149a53"));
    Aes128Gcm.encrypt(ct[0..0], &tag, "", "", nonce, key);
    try #expect(tag[0..] == unhex(&b, "b836462eb1a88e0620986b5d2b3145ef"));
}
