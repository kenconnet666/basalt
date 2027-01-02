//*
AES-128 / AES-256（FIPS 197），几种用法：AES-GCM（NIST SP 800-38D，TLS 1.3 的 TLS_AES_128_GCM_SHA256 / TLS_AES_256_GCM_SHA384）、
CBC 和 CTR（NIST SP 800-38A，只为读写别处定好的格式）。
AES 用 #aes_round 这组内建（x86 是 AES-NI，aarch64 是 ARMv8 的加密扩展），GHASH 用无进位乘（#clmul，选成 pclmulqdq / pmull）；
没有这些指令的用软件的（aes_soft.bsl，位切片，不查表）。两条路用多少时间都不看内容。能并着来的一次做 8 块（AES 的流水线排满）。

    var tag: [16]u8 = undefined;
    Aes128Gcm.encrypt(ct, &tag, pt, ad, nonce, key);
    try Aes128Gcm.decrypt(pt, ct, tag, ad, nonce, key);    // 标签不对是 error.authentication_failed

自己定格式用 GCM（或者 ChaCha20Poly1305）：CBC、CTR 改过的密文照样解得出东西来，另外要配 MAC，先验 MAC 再解。
*//

import std.core.mem;
import ..kdf.{timing_safe_eql};
import .aes_soft.{plain_schedule, soft_schedule, soft_encrypt8, soft_decrypt8, soft_clmul};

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

/// 这台机器有没有 AES 和无进位乘的指令（aes_cpu.x86_64.bsl、aes_cpu.aarch64.bsl；别的架构都没有，编译期就知道）。没有的用软件的：
/// 一样对，慢十几倍，能挑的话挑 ChaCha20-Poly1305
pub fn aes_fast() bool {
    return aes_hw and aes_cpu_ready();
}

/// 加密的轮密钥：AES-128 11 个、AES-256 15 个
pub const AesKey = struct {
    rk: [15]V2, // 软件的那条路上是压着的位面（aes_soft.bsl）
    rounds: u32,
    fast: bool,

    pub fn init128(key: *const [16]u8) AesKey {
        if (!aes_hw or !aes_cpu_ready()) return .{ .rk = soft_schedule(key), .rounds = 10, .fast = false };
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
        return .{ .rk, .rounds = 10, .fast = true };
    }

    /// 192 位的很少有人用，密钥就用软件的办法展开（不查表），加密照样走硬件
    pub fn init192(key: *const [24]u8) AesKey {
        const fast = aes_fast();
        return .{ .rk = if (fast) plain_schedule(key) else soft_schedule(key), .rounds = 12, .fast };
    }

    pub fn init256(key: *const [32]u8) AesKey {
        if (!aes_hw or !aes_cpu_ready()) return .{ .rk = soft_schedule(key), .rounds = 14, .fast = false };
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
        return .{ .rk, .rounds = 14, .fast = true };
    }

    /// 光加密一块（ECB）：拼别的用法、按格式要求反复加密用
    pub fn encrypt_block(self: *const AesKey, block: [16]u8) [16]u8 {
        return #bit_cast([16]u8, self.sealed(#bit_cast(V2, block)));
    }

    @inline(.always)
    fn sealed(self: *const AesKey, block: V2) V2 {
        if (!aes_hw or !self.fast) {
            var eight: [8]V2 = #splat([8]V2, block);
            soft_encrypt8(&self.rk, self.rounds, &eight);
            return eight[0];
        }
        var s = block ^ self.rk[0];
        for i in [1..self.rounds) { s = #aes_round(s, self.rk[i]); }
        return #aes_last_round(s, self.rk[self.rounds]);
    }

    // 8 块一起（互不依赖，AES 单元的流水线能排满）
    @target(aes_features)
    @inline(.always)
    fn encrypt8(self: *const AesKey, blocks: *[8]V2) void {
        if (!aes_hw or !self.fast) return soft_encrypt8(&self.rk, self.rounds, blocks);
        for j in [0..8) { blocks[j] ^= self.rk[0]; }
        for i in [1..self.rounds) {
            const k = self.rk[i];
            for j in [0..8) { blocks[j] = #aes_round(blocks[j], k); }
        }
        const last = self.rk[self.rounds];
        for j in [0..8) { blocks[j] = #aes_last_round(blocks[j], last); }
    }
};

/// 解密的轮密钥，从加密的算来
pub const AesInverse = struct {
    rk: [15]V2,
    rounds: u32,
    fast: bool,

    pub fn init(key: *const AesKey) AesInverse {
        if (!aes_hw or !key.fast) return .{ .rk = key.rk, .rounds = key.rounds, .fast = false };
        var out = AesInverse{ .rk = undefined, .rounds = key.rounds, .fast = true };
        const n = key.rounds;
        out.rk[0] = key.rk[n];
        for i in [1..n) { out.rk[i] = #aes_inv_mix(key.rk[n - i]); }
        out.rk[n] = key.rk[0];
        return out;
    }

    pub fn decrypt_block(self: *const AesInverse, block: [16]u8) [16]u8 {
        var eight: [8]V2 = #splat([8]V2, #bit_cast(V2, block));
        self.decrypt8(&eight);
        return #bit_cast([16]u8, eight[0]);
    }

    @target(aes_features)
    fn decrypt8(self: *const AesInverse, blocks: *[8]V2) void {
        if (!aes_hw or !self.fast) return soft_decrypt8(&self.rk, self.rounds, blocks);
        for j in [0..8) { blocks[j] ^= self.rk[0]; }
        for i in [1..self.rounds) {
            const k = self.rk[i];
            for j in [0..8) { blocks[j] = #aes_inv_round(blocks[j], k); }
        }
        const last = self.rk[self.rounds];
        for j in [0..8) { blocks[j] = #aes_inv_last_round(blocks[j], last); }
    }
};

// out = in 异或密钥流，最多八块，末一块可以不满
@inline(.always)
fn xor_blocks(out: []u8, in: []const u8, ks: *const [8]V2) void {
    if (in.len == 128) {
        for k, j in ks, [0..) { store_block(out[16 * j ..][0..16], load_block(in[16 * j ..][0..16]) ^ k); }
    } else for x, y, *o in in, mem.as_bytes(ks)[0..in.len], out { o.* = x ^ y; }
}

// ---------------------------------------------------------------- GHASH

// GCM 的块里位是反着编号的。照 RFC 8452 附录 A 换成 POLYVAL 算：块按大端读成一个数就行、不用按位倒；密钥先乘一次 x。
// 域是模 x^128 + x^127 + x^126 + x^121 + 1，乘一次还带着一个 x^-128（同 Montgomery），约起来只要两次 64 位的无进位乘
const poly: u64 = 0xc200000000000000;

@target(aes_features)
@inline(.always)
fn clmul64(comptime fast: bool, a: u64, b: u64) u128 {
    return if (comptime aes_hw and fast) #clmul(a as u128, b as u128) else soft_clmul(a, b);
}

// 十六个字节按大端读成一个数
@inline(.always)
fn big(b: []const u8) u128 {
    return mem.be(#bit_cast(u128, #load(V16, b)));
}

// 还没约的乘积：几块的能先异或起来，最后一起约
const Product(comptime fast: bool) = struct {
    lo: u128 = 0,
    mid: u128 = 0,
    hi: u128 = 0,

    // Karatsuba：三次 64 × 64 的乘
    @target(aes_features)
    @inline(.always)
    fn add(self: *Self, a: u128, b: u128) void {
        const a0 = #trunc(u64, a);
        const a1 = #trunc(u64, a >> 64);
        const b0 = #trunc(u64, b);
        const b1 = #trunc(u64, b >> 64);
        self.lo ^= clmul64(fast, a0, b0);
        self.hi ^= clmul64(fast, a1, b1);
        self.mid ^= clmul64(fast, a0 ^ a1, b0 ^ b1);
    }

    @target(aes_features)
    @inline(.always)
    fn reduce(self: *const Self) u128 {
        const mid = self.mid ^ self.lo ^ self.hi;
        var lo = self.lo ^ mid << 64;
        for _ in [0..2) { lo = (lo << 64 | lo >> 64) ^ clmul64(fast, #trunc(u64, lo), poly); }
        return self.hi ^ mid >> 64 ^ lo;
    }
};

const Ghash(comptime fast: bool) = struct {
    h: [8]u128, // 密钥的一次方到八次方
    y: u128 = 0,

    @target(aes_features)
    fn init(key: *const [16]u8) Self {
        const k = big(key);
        var out = Self{ .h = undefined };
        out.h[0] = k << 1 ^ (if (k >> 127 != 0) poly as u128 << 64 | 1 else 0);
        for i in [1..8) {
            var p = Product(fast){};
            p.add(out.h[i - 1], out.h[0]);
            out.h[i] = p.reduce();
        }
        return out;
    }

    // 一段数据（最后不满 16 字节的补 0）。八块一起：y·h^8 + x1·h^7…，乘积加在一起约一次
    @target(aes_features)
    fn update(self: *Self, data: []const u8) void {
        var p = data;
        while (p.len >= 128) {
            var sum = Product(fast){};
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
            var one = Product(fast){};
            one.add(self.y ^ big(&block), self.h[0]);
            self.y = one.reduce();
            p = p[n..];
        }
    }
};

// ---------------------------------------------------------------- GCM

pub const Aes128Gcm = AesGcm(AesKey128);
pub const Aes256Gcm = AesGcm(AesKey256);

pub const AesKey128 = struct {
    pub const len: usize = 16;
    pub fn schedule(k: *const [16]u8) AesKey {
        return AesKey.init128(k);
    }
};

pub const AesKey192 = struct {
    pub const len: usize = 24;
    pub fn schedule(k: *const [24]u8) AesKey {
        return AesKey.init192(k);
    }
};

pub const AesKey256 = struct {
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
            for *k, j in &ks, [0 as u32 ..) { k.* = base | V2{ 0, mem.be((counter +% j) as u64) }; }
            aes.encrypt8(&ks);
            counter +%= 8;
            const n = #min(in.len - i, 128);
            xor_blocks(out[i..][0..n], in[i..][0..n], &ks);
        }
    }

    fn tag_of(aes: *const AesKey, ct: []const u8, ad: []const u8, nonce: [12]u8) [16]u8 {
        return if (aes_hw and aes.fast) tag_by(aes, true, ct, ad, nonce) else tag_by(aes, false, ct, ad, nonce);
    }

    fn tag_by(aes: *const AesKey, comptime fast: bool, ct: []const u8, ad: []const u8, nonce: [12]u8) [16]u8 {
        var hb: [16]u8 = undefined;
        store_block(&hb, aes.sealed(#zero(V2)));
        var g = Ghash(fast).init(&hb);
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
        store_block(&ek, aes.sealed(load_block(&j0)));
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

// ---------------------------------------------------------------- CBC、CTR

pub const Aes128Cbc = AesCbc(AesKey128);
pub const Aes256Cbc = AesCbc(AesKey256);

/// CBC：每块先和上一块密文异或再加密。KeePass、加密的 PEM 私钥、7z、Office 的加密文件用它。密文有没有被改过它不知道
pub const AesCbc(K: type) = struct {
    pub const key_len: usize = K.len;
    pub const iv_len: usize = 16;

    /// 补齐以后多长：补到 16 的倍数，本来就是的再补一整块（PKCS#7）
    pub fn padded_len(n: usize) usize {
        return n + 16 - n % 16;
    }

    /// 补齐、加密；ct 要有 padded_len(pt.len) 长。iv 每次都要新的、猜不着的（crypto.random_bytes）
    pub fn encrypt(ct: []u8, pt: []const u8, iv: [16]u8, key: [K.len]u8) void {
        const whole = pt.len / 16 * 16;
        var chain = iv;
        encrypt_blocks(ct[0..whole], pt[0..whole], &chain, key);
        var last: [16]u8 = #splat([16]u8, (16 - (pt.len - whole)) as u8);
        mem.copy(last[0 .. pt.len - whole], pt[whole..]);
        encrypt_blocks(ct[whole..][0..16], &last, &chain, key);
    }

    /// 解密、去掉补的：给的是 pt 的前一段。pt 要和 ct 一样长（可以是同一段）。长度不是整块、补的不对是 error.bad_padding——
    /// 先验过 MAC 再解，别把“补的不对”告诉发密文来的人（照着这个能一个字节一个字节地猜出原文）
    pub fn decrypt(pt: []u8, ct: []const u8, iv: [16]u8, key: [K.len]u8) ![]u8 {
        if (ct.len == 0 or ct.len % 16 != 0) return error.bad_padding;
        var chain = iv;
        decrypt_blocks(pt[0..ct.len], ct, &chain, key);
        const last = pt[ct.len - 16 .. ct.len];
        const n = last[15];
        var wrong: u8 = if (n == 0 or n > 16) 1 else 0;
        for x, i in last, [0 as u8 ..) { wrong |= if (16 - i <= n) x ^ n else 0; } // 十六个字节都看一遍
        if (wrong != 0) return error.bad_padding;
        return pt[0 .. ct.len - n];
    }

    /// 不补齐：in 要是整块的。iv 换成最后一块密文，接着做后面的
    @target(aes_features)
    pub fn encrypt_blocks(out: []u8, in: []const u8, iv: *[16]u8, key: [K.len]u8) void {
        if (in.len % 16 != 0) #panic("AesCbc: whole blocks of 16 bytes only");
        const aes = K.schedule(&key);
        var chain = load_block(iv);
        var i: usize = 0;
        while (i < in.len) : (i += 16) {
            chain = aes.sealed(chain ^ load_block(in[i..][0..16]));
            store_block(out[i..][0..16], chain);
        }
        store_block(iv, chain);
    }

    /// 同上，解密（out 和 in 可以是同一段）
    @target(aes_features)
    pub fn decrypt_blocks(out: []u8, in: []const u8, iv: *[16]u8, key: [K.len]u8) void {
        if (in.len % 16 != 0) #panic("AesCbc: whole blocks of 16 bytes only");
        const aes = AesInverse.init(&K.schedule(&key));
        var chain = load_block(iv);
        var i: usize = 0;
        while (i < in.len) {
            const n = #min((in.len - i) / 16, 8);
            var ct: [8]V2 = #zero([8]V2);
            for j in [0..n) { ct[j] = load_block(in[i + 16 * j ..][0..16]); }
            var pt = ct;
            aes.decrypt8(&pt);
            for j in [0..n) {
                store_block(out[i + 16 * j ..][0..16], pt[j] ^ chain);
                chain = ct[j];
            }
            i += 16 * n;
        }
        store_block(iv, chain);
    }
};

pub const Aes128Ctr = AesCtr(AesKey128, .big);
pub const Aes256Ctr = AesCtr(AesKey256, .big);

/// 计数器模式：加密一串往上数的块，和内容异或；加密、解密是同一件事。一段段地喂，长短随便：
///     var s = crypto.Aes256Ctr.init(key, counter);
///     s.xor(out, in);
/// 计数器是十六个字节的一个数，按大端数的最多；WinZip 的 AES 按小端（AesCtr(crypto.AesKey256, .little)）。同一把钥匙下
/// 计数器不能重。密文有没有被改过它不知道
pub const AesCtr(K: type, comptime order: mem.Endian) = struct {
    pub const key_len: usize = K.len;

    aes: AesKey,
    at: u128,
    ks: [8]V2 = undefined, // 算好了的密钥流，用到第 used 个字节
    used: usize = 128,

    pub fn init(key: [K.len]u8, counter: [16]u8) Self {
        return .{ .aes = K.schedule(&key), .at = mem.read(u128, &counter, order) };
    }

    /// out 和 in 可以是同一段
    @target(aes_features)
    pub fn xor(self: *Self, out: []u8, in: []const u8) void {
        var i: usize = 0;
        while (i < in.len) {
            if (self.used == 128) {
                for *k, j in &self.ks, [0 as u128 ..) {
                    var b: [16]u8 = undefined;
                    mem.write(u128, &b, self.at +% j, order);
                    k.* = load_block(&b);
                }
                self.aes.encrypt8(&self.ks);
                self.at +%= 8;
                self.used = 0;
            }
            const n = #min(in.len - i, 128 - self.used);
            if (n == 128) xor_blocks(out[i..][0..n], in[i..][0..n], &self.ks)
            else for x, y, *o in in[i..][0..n], mem.as_bytes(&self.ks)[self.used..][0..n], out[i..][0..n] {
                o.* = x ^ y;
            }
            self.used += n;
            i += n;
        }
    }
};

// ---------------------------------------------------------------- 测试

import std.core.hash;
import std.core.num;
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
    store_block(&out, a128.sealed(load_block(&pt)));
    try #expect(out[0..] == unhex(&b, "69c4e0d86a7b0430d8cdb78070b4c55a"));
    const a256 = AesKey.init256(&k32);
    store_block(&out, a256.sealed(load_block(&pt)));
    try #expect(out[0..] == unhex(&b, "8ea2b7ca516745bfeafc49904b496089"));
    const a192 = AesKey.init192(&k32[0..24].*);
    try #expect((a192.encrypt_block(pt))[0..] == unhex(&b, "dda97ca4864cdfe06eaf70a0ec0d7191"));
    try #expect(AesInverse.init(&a192).decrypt_block(a192.encrypt_block(pt)) == pt);
    try #expect(a256.encrypt_block(pt) == out and AesInverse.init(&a256).decrypt_block(out) == pt);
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

const nist_text = "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
    ++ "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710";

test "AES-CBC、AES-CTR：SP 800-38A 的例子；补齐的各种长度；改过的、长度不对的" {
    var b: [128]u8 = undefined;
    var pt: [64]u8 = undefined;
    _ = unhex(&pt, nist_text);
    var k16: [16]u8 = undefined;
    _ = unhex(&k16, "2b7e151628aed2a6abf7158809cf4f3c");
    var iv: [16]u8 = undefined;
    for *x, i in &iv, [0 as u8 ..) { x.* = i; }
    var ct: [80]u8 = undefined;
    Aes128Cbc.encrypt(&ct, &pt, iv, k16); // 正好四块：再补一整块
    try #expect(Aes128Cbc.padded_len(64) == 80 and Aes128Cbc.padded_len(0) == 16 and Aes128Cbc.padded_len(63) == 64);
    try #expect(ct[0..64].eql(unhex(
        &b,
        "7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b273bed6b8e3c1743b7116e69e222295163ff1caa1681fac09120eca307586e1a7"
    )));
    var back: [80]u8 = undefined;
    try #expect((try Aes128Cbc.decrypt(&back, &ct, iv, k16)).eql(&pt));
    try #expect((try Aes128Cbc.decrypt(&ct, &ct, iv, k16)).eql(&pt)); // 原地

    var k32: [32]u8 = undefined;
    _ = unhex(&k32, "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4");
    var counter: [16]u8 = undefined;
    for *x, i in &counter, [0xf0 as u8 ..) { x.* = i; }
    var s = Aes256Ctr.init(k32, counter);
    for cut in ([_][2]usize{ .{ 0, 5 }, .{ 5, 32 }, .{ 32, 64 } }) { s.xor(ct[cut[0]..cut[1]], pt[cut[0]..cut[1]]); } // 长短不齐
    try #expect(ct[0..64].eql(unhex(
        &b,
        "601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c52b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6"
    )));
    var long: [1000]u8 = #splat([1000]u8, 0);
    var parts = long;
    s = Aes256Ctr.init(k32, #splat([16]u8, 0xff)); // 加一就绕回 0
    s.xor(&long, &long);
    s = Aes256Ctr.init(k32, #splat([16]u8, 0xff));
    var at: usize = 0;
    while (at < 1000) { const n = #min(at % 200 + 1, 1000 - at); s.xor(parts[at..][0..n], parts[at..][0..n]); at += n; }
    try #expect(long[0..].eql(&parts));

    for n in [0 as usize .. 33) {
        const sealed = ct[0..Aes256Cbc.padded_len(n)];
        Aes256Cbc.encrypt(sealed, pt[0..n], iv, k32);
        try #expect((try Aes256Cbc.decrypt(back[0..sealed.len], sealed, iv, k32)).eql(pt[0..n]));
        sealed[^1] ^= 1; // 末一块全乱了：十有八九补的不对
        _ = Aes256Cbc.decrypt(back[0..sealed.len], sealed, iv, k32) catch |e| { try #expect(e == error.bad_padding); };
    }
    try #expect_error(error.bad_padding, Aes128Cbc.decrypt(&back, ct[0..17], iv, k16));
    try #expect_error(error.bad_padding, Aes128Cbc.decrypt(&back, "", iv, k16));
}

test "软件的 AES 和无进位乘：和有指令的那条路一样；GCM 两条路出来的标签一样" {
    var seed: [32]u8 = undefined;
    for round in [0 as u32 .. 40) {
        for *x, i in &seed, [0 as u32 ..) { x.* = #trunc(u8, hash.crc32(mem.as_bytes(&[2]u32{ round, i }))); }
        var blocks: [8]V2 = undefined;
        for *v, i in &blocks, [0 as u64 ..) {
            v.* = V2{ i *% 0x9e3779b97f4a7c15 ^ round as u64, i << 40 | round as u64 };
        }
        for long in ([_]bool{ false, true }) {
            const soft = AesKey{
                .rk = soft_schedule(if (long) &seed else seed[0..16]), .rounds = if (long) 14 else 10, .fast = false
            };
            const any = if (long) AesKey.init256(&seed) else AesKey.init128(&seed[0..16].*);
            var x = blocks;
            var y = blocks;
            soft.encrypt8(&x);
            any.encrypt8(&y);
            try #expect(mem.as_bytes(&x).eql(mem.as_bytes(&y)));
            AesInverse.init(&soft).decrypt8(&x);
            AesInverse.init(&any).decrypt8(&y);
            try #expect(mem.as_bytes(&x).eql(mem.as_bytes(&blocks)) and mem.as_bytes(&y).eql(mem.as_bytes(&blocks)));
            try #expect(AesGcm(AesKey256).tag_of(&soft, seed[0..29], "more", seed[0..12].*)
                == AesGcm(AesKey256).tag_of(&any, seed[0..29], "more", seed[0..12].*));
        }
    }
    try #expect(soft_clmul(3, 3) == 5
        and soft_clmul(1 << 63, 1 << 63) == 1 << 126
        and soft_clmul(num.max_of(u64), 2) == (num.max_of(u64) as u128) << 1);
}
