//*
RSA 的签名和验签（RFC 8017）：PKCS#1 v1.5（证书链里最常见的 sha256WithRSAEncryption 这类）和 PSS（TLS 1.3 的 rsa_pss_rsae_* /
rsa_pss_pss_*，盐的长度等于哈希的长度，同 RFC 8446 第 4.2.3 节），哈希是 SHA-256 / 384 / 512。模数 1024～4096 位，走 mont.bsl 的
Montgomery 运算。签名用私钥的 CRT（模 p、模 q 各算一半再拼），幂按 4 位一窗、每次把 16 个预先算好的都扫一遍按掩码挑（常数时间），
签完用公钥验一遍再给出去（算错了的签名会泄漏私钥：Bellcore 攻击）。

    const sk = try RsaPrivateKey.from_der(der);                  // PKCS#1 的 RSAPrivateKey 或者 PKCS#8
    const sig = try rsa.sign_pss(Sha256, &out, &digest, &sk);

    const pk = try RsaPublicKey.from_pkcs1_der(der);             // 或者 from_components(n, e)
    try rsa.verify_pkcs1v15(Sha256, sig, &digest, &pk);     // digest 是消息的哈希（长度要对）
    try rsa.verify_pss(Sha256, sig, &digest, &pk);
*//

import .mont.{Modulus, max_limbs, less};
import .kdf.{random_bytes};

pub const RsaError = error{ bad_encoding, unsupported_key, signature_verification_failed };

pub const RsaPublicKey = struct {
    n: [max_limbs]u64, // 模数，小端的字
    e: u64,
    limbs: usize,
    k: usize, // 模数的字节数

    // 大端的模数和指数（前导 0 可以有）
    pub fn from_components(n_be: []const u8, e_be: []const u8) RsaError!RsaPublicKey {
        var n = n_be;
        while (n.len > 0 and n[0] == 0) n = n[1..];
        var e = e_be;
        while (e.len > 0 and e[0] == 0) e = e[1..];
        if (n.len < 128 or n.len > 8 * max_limbs or n[^1] & 1 == 0) return error.unsupported_key; // 1024～4096 位、奇数
        if (e.len == 0 or e.len > 8) return error.unsupported_key;
        var pk = RsaPublicKey{ .n = #zero([max_limbs]u64), .e = 0, .limbs = (n.len + 7) / 8, .k = n.len };
        for i in [0..n.len) {
            const bit = 8 * i;
            pk.n[bit / 64] |= (n[n.len - 1 - i] as u64) << ((bit % 64) as u6);
        }
        for b in e { pk.e = pk.e << 8 | b; }
        if (pk.e < 3 or pk.e & 1 == 0) return error.unsupported_key;
        return pk;
    }

    // PKCS#1 的 RSAPublicKey：SEQUENCE { INTEGER n, INTEGER e }
    pub fn from_pkcs1_der(der: []const u8) RsaError!RsaPublicKey {
        var r = Der{ .s = der };
        var seq = Der{ .s = r.take(0x30) catch |err| return err };
        if (r.s.len != 0) return error.bad_encoding;
        const n = seq.integer() catch |err| return err;
        const e = seq.integer() catch |err| return err;
        if (seq.s.len != 0) return error.bad_encoding;
        return from_components(n, e);
    }
};

// 读 DER 的一个元素（只认短的、和最多 2 个字节的长度）
const Der = struct {
    s: []const u8,

    fn take(self: *Der, tag: u8) RsaError![]const u8 {
        if (self.s.len < 2 or self.s[0] != tag) return error.bad_encoding;
        var len: usize = self.s[1];
        var at: usize = 2;
        if (len & 0x80 != 0) {
            const n = len & 0x7f;
            if (n == 0 or n > 2 or self.s.len < 2 + n) return error.bad_encoding;
            len = 0;
            for i in [0..n) { len = len << 8 | self.s[2 + i]; }
            at = 2 + n;
        }
        if (self.s.len - at < len) return error.bad_encoding;
        const out = self.s[at .. at + len];
        self.s = self.s[at + len ..];
        return out;
    }

    // INTEGER 的内容（不管正负，版本号用）
    fn integer_any(self: *Der) RsaError![]const u8 {
        return self.take(0x02);
    }

    // 正的 INTEGER（去掉补的那个前导 0）
    fn integer(self: *Der) RsaError![]const u8 {
        const v = self.take(0x02) catch |err| return err;
        if (v.len == 0 or v[0] & 0x80 != 0) return error.bad_encoding;
        return v;
    }
};

// sig^e mod n，写成 k 个字节（大端）；sig 要正好 k 个字节、小于 n
fn public_op(out: []u8, sig: []const u8, pk: *const RsaPublicKey) RsaError!void {
    if (sig.len != pk.k) return error.signature_verification_failed;
    const nl = pk.limbs;
    var s = #zero([max_limbs]u64);
    for i in [0..sig.len) {
        const bit = 8 * i;
        s[bit / 64] |= (sig[sig.len - 1 - i] as u64) << ((bit % 64) as u6);
    }
    if (!less(s[0..nl], pk.n[0..nl])) return error.signature_verification_failed;
    var rr = #zero([max_limbs]u64);
    const m = Modulus.init(pk.n[0..nl], rr[0..nl]);
    var base = #zero([max_limbs]u64);
    m.mul(base[0..nl], s[0..nl], rr[0..nl]); // s·R
    var acc = base;
    var t = #zero([max_limbs]u64);
    // e 是公开的：从最高位往下平方、乘
    var bit: u32 = 63 - #clz(pk.e);
    while (bit > 0) {
        bit -= 1;
        m.mul(t[0..nl], acc[0..nl], acc[0..nl]);
        acc = t;
        if ((pk.e >> (bit as u6)) & 1 == 1) {
            m.mul(t[0..nl], acc[0..nl], base[0..nl]);
            acc = t;
        }
    }
    var one = #zero([max_limbs]u64);
    one[0] = 1;
    m.mul(t[0..nl], acc[0..nl], one[0..nl]);
    for i in [0..pk.k) {
        const b = 8 * i;
        out[pk.k - 1 - i] = #trunc(u8, t[b / 64] >> ((b % 64) as u6));
    }
}

// ---------------------------------------------------------------- 私钥

const half_limbs: usize = max_limbs / 2;

pub const RsaPrivateKey = struct {
    pk: RsaPublicKey,
    p: [half_limbs]u64,
    q: [half_limbs]u64,
    dp: [half_limbs]u64,
    dq: [half_limbs]u64,
    qinv: [half_limbs]u64,
    hl: usize, // p、q 的字数

    // PKCS#1 的 RSAPrivateKey（SEQUENCE { 0, n, e, d, p, q, dp, dq, qinv }）或者包着它的 PKCS#8
    pub fn from_der(der: []const u8) RsaError!RsaPrivateKey {
        var r = Der{ .s = der };
        var seq = Der{ .s = r.take(0x30) catch |err| return err };
        const ver = seq.integer_any() catch |err| return err;
        if (ver.len != 1 or ver[0] != 0) return error.bad_encoding;
        if (seq.s.len > 0 and seq.s[0] == 0x30) {
            // PKCS#8：AlgorithmIdentifier（rsaEncryption）、OCTET STRING 里是 PKCS#1
            var alg = Der{ .s = seq.take(0x30) catch |err| return err };
            const oid = alg.take(0x06) catch |err| return err;
            if (!(oid == "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01")) return error.unsupported_key;
            return from_der(seq.take(0x04) catch |err| return err);
        }
        const n = seq.integer() catch |err| return err;
        const e = seq.integer() catch |err| return err;
        _ = seq.integer() catch |err| return err; // d：用 CRT 的几个
        const pp = seq.integer() catch |err| return err;
        const qq = seq.integer() catch |err| return err;
        const dp = seq.integer() catch |err| return err;
        const dq = seq.integer() catch |err| return err;
        const qinv = seq.integer() catch |err| return err;
        var sk = RsaPrivateKey{ .pk = RsaPublicKey.from_components(n, e) catch |err| return err, .p = undefined, .q = undefined, .dp = undefined, .dq = undefined, .qinv = undefined, .hl = 0 };
        sk.hl = (strip(pp).len + 7) / 8;
        if (sk.hl == 0 or sk.hl > half_limbs or (strip(qq).len + 7) / 8 > sk.hl) return error.unsupported_key;
        load(&sk.p, pp) catch |err| return err;
        load(&sk.q, qq) catch |err| return err;
        load(&sk.dp, dp) catch |err| return err;
        load(&sk.dq, dq) catch |err| return err;
        load(&sk.qinv, qinv) catch |err| return err;
        return sk;
    }

    // m^d mod n（m 是 k 个字节的大端，要小于 n），结果写进 out（k 个字节）
    fn private_op(self: *const RsaPrivateKey, out: []u8, m_bytes: []const u8) RsaError!void {
        const k = self.pk.k;
        const nl = self.pk.limbs;
        const hl = self.hl;
        var m = #zero([max_limbs]u64);
        load_be(&m, m_bytes);
        if (!less(m[0..nl], self.pk.n[0..nl])) return error.bad_encoding;
        // m1 = m^dp mod p，m2 = m^dq mod q
        var m1 = #zero([half_limbs]u64);
        var m2 = #zero([half_limbs]u64);
        mod_exp_half(&m1, &m, nl, &self.p, &self.dp, hl);
        mod_exp_half(&m2, &m, nl, &self.q, &self.dq, hl);
        // h = qinv·(m1 - m2) mod p
        var rrp = #zero([half_limbs]u64);
        const mp = Modulus.init(self.p[0..hl], rrp[0..hl]);
        var m2p = #zero([half_limbs]u64);
        mp.reduce(m2p[0..hl], m2[0..hl]); // q 可能比 p 大一点：先模 p
        var diff = #zero([half_limbs]u64);
        mp.sub(diff[0..hl], m1[0..hl], m2p[0..hl]);
        var h = #zero([half_limbs]u64);
        mp.mod_mul(h[0..hl], diff[0..hl], self.qinv[0..hl]);
        // m = m2 + h·q（不取模：小于 n）
        var res = #zero([max_limbs]u64);
        for i in [0..hl) {
            var c: u64 = 0;
            for j in [0..hl) {
                const t = (res[i + j] as u128) + (h[i] as u128) * (self.q[j] as u128) + (c as u128);
                res[i + j] = #trunc(u64, t);
                c = #trunc(u64, t >> 64);
            }
            res[i + hl] = c;
        }
        var c: u64 = 0;
        for i in [0..nl) {
            const t = (res[i] as u128) + (if (i < hl) m2[i] else 0) as u128 + (c as u128);
            res[i] = #trunc(u64, t);
            c = #trunc(u64, t >> 64);
        }
        for i in [0..k) {
            const b = 8 * i;
            out[k - 1 - i] = #trunc(u8, res[b / 64] >> ((b % 64) as u6));
        }
        // 用公钥验一遍：算错了不给出去
        var back: [8 * max_limbs]u8 = undefined;
        public_op(back[0..k], out[0..k], &self.pk) catch return error.bad_encoding;
        var bad: u8 = 0;
        for i in [0..k) { bad |= back[i] ^ m_bytes[i]; }
        if (bad != 0) return error.bad_encoding;
    }
};

fn strip(v: []const u8) []const u8 {
    var x = v;
    while (x.len > 0 and x[0] == 0) x = x[1..];
    return x;
}

// 大端的正整数 → 小端的字（放得下）
fn load(out: []u64, be: []const u8) RsaError!void {
    const v = strip(be);
    if (v.len > 8 * out.len) return error.unsupported_key;
    for *x in out { x.* = 0; }
    for i in [0..v.len) {
        const bit = 8 * i;
        out[bit / 64] |= (v[v.len - 1 - i] as u64) << ((bit % 64) as u6);
    }
}

fn load_be(out: []u64, be: []const u8) void {
    for *x in out { x.* = 0; }
    for i in [0..be.len) {
        const bit = 8 * i;
        out[bit / 64] |= (be[be.len - 1 - i] as u64) << ((bit % 64) as u6);
    }
}

// out = m^e mod p，m 有 nl 个字（比 p 长：先模 p），p、e 有 hl 个字；4 位一窗、常数时间地挑
fn mod_exp_half(out: *[half_limbs]u64, m: *const [max_limbs]u64, nl: usize, p: *const [half_limbs]u64, e: *const [half_limbs]u64, hl: usize) void {
    var rr = #zero([half_limbs]u64);
    const mp = Modulus.init(p[0..hl], rr[0..hl]);
    // m mod p：m = hi·R + lo（R = 2^(64·hl)），hi·R mod p = mul(hi, R²)
    var lo = #zero([half_limbs]u64);
    var hi = #zero([half_limbs]u64);
    for i in [0..hl) { lo[i] = m[i]; }
    for i in [0 .. nl - hl) { hi[i] = m[hl + i]; }
    var a = #zero([half_limbs]u64);
    var b = #zero([half_limbs]u64);
    mp.mul(a[0..hl], hi[0..hl], rr[0..hl]);
    mp.reduce(b[0..hl], lo[0..hl]);
    var base = #zero([half_limbs]u64);
    mp.add(base[0..hl], a[0..hl], b[0..hl]);
    // Montgomery 形式的 base^0..base^15
    var table: [16][half_limbs]u64 = undefined;
    var one = #zero([half_limbs]u64);
    one[0] = 1;
    table[0] = #zero([half_limbs]u64);
    mp.mul(table[0][0..hl], one[0..hl], rr[0..hl]); // R mod p
    table[1] = #zero([half_limbs]u64);
    mp.mul(table[1][0..hl], base[0..hl], rr[0..hl]);
    for i in [2..16) {
        table[i] = #zero([half_limbs]u64);
        mp.mul(table[i][0..hl], table[i - 1][0..hl], table[1][0..hl]);
    }
    var acc = table[0];
    var t = #zero([half_limbs]u64);
    var i: usize = hl * 16; // 4 位一窗，从最高的窗往下
    while (i > 0) {
        i -= 1;
        for _ in [0..4) {
            mp.mul(t[0..hl], acc[0..hl], acc[0..hl]);
            acc = t;
        }
        const w = (e[i / 16] >> ((4 * (i % 16)) as u6)) & 15;
        // 16 个都扫一遍，按掩码挑出第 w 个（不按秘密的指数查表）
        var sel = #zero([half_limbs]u64);
        for j in [0..16) {
            const mask = 0 -% (((j as u64) ^ w) == 0) as u64;
            for k in [0..hl) { sel[k] |= table[j][k] & mask; }
        }
        mp.mul(t[0..hl], acc[0..hl], sel[0..hl]);
        acc = t;
    }
    mp.mul(out[0..hl], acc[0..hl], one[0..hl]);
}

// PKCS#1 v1.5 签名：EM = 00 01 FF…FF 00 || DigestInfo || 哈希，签名写进 out（k 个字节），返回它
pub fn sign_pkcs1v15(H: type, out: []u8, digest: []const u8, sk: *const RsaPrivateKey) RsaError![]u8 {
    const k = sk.pk.k;
    if (digest.len != H.digest_len or out.len < k) return error.bad_encoding;
    const info = digest_info(H);
    const t_len = info.len + H.digest_len;
    if (k < t_len + 11) return error.unsupported_key;
    var em: [8 * max_limbs]u8 = undefined;
    em[0] = 0;
    em[1] = 1;
    const ps_end = k - t_len - 1;
    for i in [2..ps_end) { em[i] = 0xff; }
    em[ps_end] = 0;
    for i in [0..info.len) { em[ps_end + 1 + i] = info[i]; }
    for i in [0..H.digest_len) { em[k - H.digest_len + i] = digest[i]; }
    sk.private_op(out[0..k], em[0..k]) catch |err| return err;
    return out[0..k];
}

// PSS 签名（RFC 8017 第 9.1.1 节），盐是随机的、和哈希一样长，MGF1 用同一个哈希
pub fn sign_pss(H: type, out: []u8, digest: []const u8, sk: *const RsaPrivateKey) RsaError![]u8 {
    const k = sk.pk.k;
    if (digest.len != H.digest_len or out.len < k) return error.bad_encoding;
    const top = sk.pk.n[sk.pk.limbs - 1];
    const mod_bits = (sk.pk.limbs - 1) * 64 + (64 - #clz(top) as usize);
    const em_bits = mod_bits - 1;
    const em_len = (em_bits + 7) / 8;
    const hlen = H.digest_len;
    if (em_len < 2 * hlen + 2) return error.unsupported_key;
    var salt: [64]u8 = undefined;
    random_bytes(salt[0..hlen]);
    var h = H.init();
    const zeros = #zero([8]u8);
    h.update(&zeros);
    h.update(digest);
    h.update(salt[0..hlen]);
    const mh = h.final();
    var em_full = #zero([8 * max_limbs]u8);
    const em = em_full[k - em_len .. k];
    const db_len = em_len - hlen - 1;
    // DB = 00…00 || 01 || 盐，异或上 MGF1(H)
    em[db_len - hlen - 1] = 1;
    for i in [0..hlen) { em[db_len - hlen + i] = salt[i]; }
    mgf1_xor(H, em[0..db_len], &mh);
    const unused = (8 * em_len - em_bits) as u3;
    if (unused != 0) em[0] &= 0xff >> unused;
    for i in [0..hlen) { em[db_len + i] = mh[i]; }
    em[em_len - 1] = 0xbc;
    sk.private_op(out[0..k], em_full[0..k]) catch |err| return err;
    return out[0..k];
}

// 哈希的 DigestInfo 前缀（DER，RFC 8017 第 9.2 节的注 1）
fn digest_info(H: type) []const u8 {
    if (H.digest_len == 32) return "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";
    if (H.digest_len == 48) return "\x30\x41\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x02\x05\x00\x04\x30";
    return "\x30\x51\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x03\x05\x00\x04\x40";
}

// PKCS#1 v1.5：EM = 00 01 FF…FF 00 || DigestInfo || 哈希
pub fn verify_pkcs1v15(H: type, sig: []const u8, digest: []const u8, pk: *const RsaPublicKey) RsaError!void {
    if (digest.len != H.digest_len) return error.signature_verification_failed;
    var em: [8 * max_limbs]u8 = undefined;
    public_op(em[0..pk.k], sig, pk) catch |err| return err;
    const info = digest_info(H);
    const t_len = info.len + H.digest_len;
    if (pk.k < t_len + 11) return error.signature_verification_failed;
    var bad: u8 = em[0] | (em[1] ^ 1);
    const ps_end = pk.k - t_len - 1;
    for i in [2..ps_end) { bad |= em[i] ^ 0xff; }
    bad |= em[ps_end];
    for i in [0..info.len) { bad |= em[ps_end + 1 + i] ^ info[i]; }
    for i in [0..H.digest_len) { bad |= em[pk.k - H.digest_len + i] ^ digest[i]; }
    if (bad != 0) return error.signature_verification_failed;
}

// MGF1（RFC 8017 附录 B.2.1）：mask 异或进 out
fn mgf1_xor(H: type, out: []u8, seed: []const u8) void {
    var counter: u32 = 0;
    var done: usize = 0;
    while (done < out.len) {
        var h = H.init();
        h.update(seed);
        const c = [4]u8{ #trunc(u8, counter >> 24), #trunc(u8, counter >> 16), #trunc(u8, counter >> 8), #trunc(u8, counter) };
        h.update(&c);
        const block = h.final();
        const n = #min(out.len - done, H.digest_len);
        for i in [0..n) { out[done + i] ^= block[i]; }
        done += n;
        counter += 1;
    }
}

// PSS（RFC 8017 第 9.1.2 节的 EMSA-PSS-VERIFY），MGF1 用同一个哈希，盐的长度等于哈希的长度
pub fn verify_pss(H: type, sig: []const u8, digest: []const u8, pk: *const RsaPublicKey) RsaError!void {
    if (digest.len != H.digest_len) return error.signature_verification_failed;
    var em_full: [8 * max_limbs]u8 = undefined;
    public_op(em_full[0..pk.k], sig, pk) catch |err| return err;
    // emBits = 模数的位数 - 1；emLen = ceil(emBits / 8)
    const top = pk.n[pk.limbs - 1];
    const mod_bits = (pk.limbs - 1) * 64 + (64 - #clz(top) as usize);
    const em_bits = mod_bits - 1;
    const em_len = (em_bits + 7) / 8;
    const em = em_full[pk.k - em_len .. pk.k];
    if (pk.k > em_len and em_full[0] != 0) return error.signature_verification_failed;
    const hlen = H.digest_len;
    const slen = hlen;
    if (em_len < hlen + slen + 2 or em[em_len - 1] != 0xbc) return error.signature_verification_failed;
    const db_len = em_len - hlen - 1;
    const h_part = em[db_len .. db_len + hlen];
    const unused_bits = (8 * em_len - em_bits) as u3;
    if (unused_bits != 0 and em[0] >> ((8 - (unused_bits as u32)) as u3) != 0) return error.signature_verification_failed;
    var db: [8 * max_limbs]u8 = undefined;
    for i in [0..db_len) { db[i] = em[i]; }
    mgf1_xor(H, db[0..db_len], h_part);
    if (unused_bits != 0) db[0] &= 0xff >> unused_bits;
    // DB = 00…00 || 01 || 盐
    const ps_len = db_len - slen - 1;
    var bad: u8 = db[ps_len] ^ 1;
    for i in [0..ps_len) { bad |= db[i]; }
    if (bad != 0) return error.signature_verification_failed;
    var h = H.init();
    const zeros = #zero([8]u8);
    h.update(&zeros);
    h.update(digest);
    h.update(db[db_len - slen .. db_len]);
    const want = h.final();
    for i in [0..hlen) { bad |= want[i] ^ h_part[i]; }
    if (bad != 0) return error.signature_verification_failed;
}

// ---------------------------------------------------------------- 测试

import .sha2.{Sha256, Sha384};
import .kdf.{unhex};

fn rsa_case(H: type, der_hex: []const u8, digest_hex: []const u8, v15_hex: []const u8, pss_hex: []const u8) anyerror!void {
    var der: [600]u8 = undefined;
    const pk = RsaPublicKey.from_pkcs1_der(unhex(&der, der_hex)) catch |err| return err;
    var digest: [H.digest_len]u8 = undefined;
    _ = unhex(&digest, digest_hex);
    var sb: [512]u8 = undefined;
    const v15 = unhex(&sb, v15_hex);
    verify_pkcs1v15(H, v15, &digest, &pk) catch |err| return err;
    #expect(if (verify_pss(H, v15, &digest, &pk)) |_| false else |_| true) catch |err| return err;
    var pb: [512]u8 = undefined;
    const pss = unhex(&pb, pss_hex);
    verify_pss(H, pss, &digest, &pk) catch |err| return err;
    #expect(if (verify_pkcs1v15(H, pss, &digest, &pk)) |_| false else |_| true) catch |err| return err;
    digest[0] ^= 1;
    #expect(if (verify_pkcs1v15(H, v15, &digest, &pk)) |_| false else |_| true) catch |err| return err;
    #expect(if (verify_pss(H, pss, &digest, &pk)) |_| false else |_| true) catch |err| return err;
    digest[0] ^= 1;
    pb[100] ^= 0x10;
    #expect(if (verify_pss(H, pss, &digest, &pk)) |_| false else |_| true) catch |err| return err;
}

test "RSA 验签：PKCS#1 v1.5 和 PSS（SHA-256、SHA-384），cryptography（OpenSSL）签的验得过，换了填充、改了哈希或者签名都验不过" {
    rsa_case(Sha256, "3082010a028201010099e0c8828c83eaf479b46992d6ceea313d16e398f89be3a35823c53914732cfb37927f460cb6fb97de2da4b69f1c0b259bc574925dab22abb76c5a72d2a940d61e0c2c977a81a88579052569c3498b9e59c2c71a6f960c4ec9d577458c294912790b0660ef9404a82d0dbde3540c2619993368ba9188179de1de6f02e6f865370b26630dab2289ea95951432be3dd7d711002d3d84cd4ecd5e1f3de3a5f455b3633c666fefffc36687638a08c02b3c9b52040ee0a7bca010b27708441a58858655fe1797d9ea1c31ae6927c889eedab822fedf342f1e3266a55c0aa2a9a02930a84b9bfaac598a8cffc66e210591bf341d6b19554246ce22e44091c371a667bd0203010001",
        "d318b749f5e628b0c97fadffbbc026aaee4abd4317dd3a6b908b0af09b315123",
        "675f41e1dcc5a060787be72c743ba10a58f8af7c4c75ab253b60a6702aa037c242ae0b79d1105afb659f90108c5070a3e4ebb6796daed6640a7863a0d63492f98f2de1ef2c65dcd5c268b48662d01cee8665aa60823106d754e00d346dc636448dd84e3f177741d49a7617d22da1929c873d0f62ab42f728b89497bd47350a464b53299ebd20bf25cf24392fd45e7c64872964aa73584deac1b176b13017c5ac8c0e8c5fade37e1c4f6a48a2e3e608eeeb1476bc3b8598f076085c06bf9c29b824b0c22de9cc0890b0a8ca3a45e3674de7f11eee665b16e677441faa6b64228248371452333b0a5a89250a6eb020e5888069b4d5d6e1d785f4e244233b1f0e9f",
        "667742cb2c45d59322d887aa77bfd9f8419f06804598170304e01ed6e12f9549e0aa6ec88f2ac69401fdb67a96c46ad4a0ca13b7f1f26d90073e4e712474f63240e816057c03d4cef1d89819a25991e27758c2d405c5f84797c1d41d09ee8c775c6abce8ec696932e3c1cce4633947d909138d86045155f2708ec814a895aea44eb9398c1a6221e4f8b019ba462578e85b6946e1e1957fe2c23bb1815f13aab249f8dad340d602cb251a0638cdc0728b0d1018ad657eb2ca7801922a5ab83977f4144dec24ca758230dc22694ea0a96d4cfd56151217d858180e23a8ae4ac257781a606d1cf75cdff9a994585f4b280be3b05f504464767bbaff1d8629fec9ab") catch |err| return err;
    rsa_case(Sha384, "3082010a0282010100a26657630213d566b11cef30367bb4c16d26c4aa95292aaac9ccf33b64349ec82e6703715a2516da20a2765b375ea7ad9728b24e2cc016f3958d1d55ed1e513fcfb30ea74d6ad6d63f08ad6f2a9e9c9954dc47390306d1e897772fdbec1d534d7a76051c3f2e290f83f766f868bb1ca888925dfa149fe9ad14acfd9ec5e8d00d233dcb3482bba4d13639dde9dea608d74726ca0e311f73730b77d4cac9077508e51bd77313dd1a5891966dee39ed990eec0c4852aff14a051548af8dacd7ebb347d2bc1fec6cfd5da9b706b235690905365917135314c5516d6480c8e77fc2a238218b6f6fe374ce0078ae851e3d289ea59f7e38d8281f4f7e5bdb6bf624369f0203010001",
        "f0953cde72a8924388a2514ee6ce959997e6bf691bd7239a71b7935df915b016e1b3b6b701d40c9dc86b634af9cd9501",
        "8b7a4d71b5d9a09d7c047e50eb231d2be97618a341b2b78dc389f378de1ffba2b708af853b5bb4412d6dddb5bf4f20f2faaefc2fd90a15cf718679b2550445135cdc072fecd5a308fd0c2b8d099c1ae89aea7f8cb0e9566695f0347d4459cda1a08b084bcfe6d1d93b0976d78f5f6ac32256ca16b7b9d3d8ed2fed961f38a0f55ca123a121092d4fa6fe656c861e00b26fad91ce3a8953cc89e6f6398637e10b42d0a16e53e06df81b72e1bfa9621e38136f0b828bc5b3a44002be9751cd38bb02281e2839753dee21a7e5822afba7a77c3a18a73349b4b8ac02c1cb0f3878bffa5424554bb1a6e67675fa8ec778a3bfac25d8c7868b70f5f5eb582a74d9e457",
        "359ff8204e775b9966eadb6dfbae96753773b2f6e958db469fda862be62309628aa71d96c354bc3b9f39da5948594fe498ee27c944dc4f070550359e807957b16749ea2150ec8dbeaad38e8b6f3f1bb93241be46d583391036673a0caed388c35c78ffff42a7dea3060f705d3b3bfee3404ed91635ff781ffeddd815578cdca91107e563d2c6f00d6a6b2e05771393c883c18737c1af2b17e350a295523461ed802c2606ac78f1adf7bd9abd62a922979e16ff31670c49814ed7a28eac6aff5097df7783168ba4c5dc509b8bfd3554076a1e16f27c8eadcd2de5942b25acbb6127546b47e4ad3ca2ab0f9ace2822a4054072bdd6d487233651093154578a0443") catch |err| return err;
}

test "RSA 签名：PKCS#1 v1.5 的和 cryptography（OpenSSL）逐字节一样；PSS 签的自己验得过、每次不一样（随机的盐）；PKCS#1 和 PKCS#8 的私钥都读得了" {
    var b: [600]u8 = undefined;
    const sk = RsaPrivateKey.from_der(#embed_file("testdata/rsa2048.der")) catch |err| return err;
    const sk8 = RsaPrivateKey.from_der(#embed_file("testdata/rsa2048_pkcs8.der")) catch |err| return err;
    var digest: [32]u8 = undefined;
    _ = unhex(&digest, "c40b8c7bf8b613cf824fb93ccc6a39bb41d05765895e2626a2ca977bd21efe73");
    var out: [512]u8 = undefined;
    const sig = sign_pkcs1v15(Sha256, &out, &digest, &sk) catch |err| return err;
    #expect(sig == unhex(&b, "1b6370f1d7df236caff573820c1aedde73a81456a87fb49858eb5d520ac3c504bac0622799fe5eae1f89155bc2a0e74a84b5b51558433135e0b65e9cbdee22d329b75fd643d1114dbb087b6a963abb3fb5193c67716285a698e4295633b201945c86ddce20288621866fb4063211c37eca6b37279d1a69fbe547265d358b42da94484f56e9deab2807453b41a11549b7dfcb476867b2cfb3254b4221057202d9f406d421b855dd9cd2d06bb2b267d38598a84f226e529884c2365d1e96fa26d357b0b536fd6b3c1cd611a3b636488918dd21ebf82c8c5060c4bad52051f36424cc71a610ac762604d39558466d4309d83fbb70286512a3291ab716e8fbfb926d")) catch |err| return err;
    var out8: [512]u8 = undefined;
    const sig8 = sign_pkcs1v15(Sha256, &out8, &digest, &sk8) catch |err| return err;
    #expect(sig8 == sig) catch |err| return err;
    var p1: [512]u8 = undefined;
    var p2: [512]u8 = undefined;
    const s1 = sign_pss(Sha256, &p1, &digest, &sk) catch |err| return err;
    const s2 = sign_pss(Sha256, &p2, &digest, &sk) catch |err| return err;
    verify_pss(Sha256, s1, &digest, &sk.pk) catch |err| return err;
    verify_pss(Sha256, s2, &digest, &sk.pk) catch |err| return err;
    #expect(!(s1 == s2)) catch |err| return err;
    var d384: [48]u8 = undefined;
    for i in [0..48) { d384[i] = #trunc(u8, i * 5); }
    var p3: [512]u8 = undefined;
    verify_pss(Sha384, sign_pss(Sha384, &p3, &d384, &sk) catch |err| return err, &d384, &sk.pk) catch |err| return err;
}
