//*
RSA 验签（RFC 8017）：PKCS#1 v1.5（证书链里最常见的 sha256WithRSAEncryption 这类）和 PSS（TLS 1.3 的 rsa_pss_rsae_* /
rsa_pss_pss_*，盐的长度等于哈希的长度，同 RFC 8446 第 4.2.3 节），哈希是 SHA-256 / 384 / 512。只验签：只碰公开的数据。
模数 1024～4096 位，s^e mod n 走 mont.bsl 的 Montgomery 运算。

    const pk = try RsaPublicKey.from_pkcs1_der(der);             // 或者 from_components(n, e)
    try rsa.verify_pkcs1v15(Sha256, sig, &digest, &pk);     // digest 是消息的哈希（长度要对）
    try rsa.verify_pss(Sha256, sig, &digest, &pk);
*//

import .mont.{Modulus, max_limbs, less};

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
        if (n.len < 128 or n.len > 8 * max_limbs or n[n.len - 1] & 1 == 0) return error.unsupported_key; // 1024～4096 位、奇数
        if (e.len == 0 or e.len > 8) return error.unsupported_key;
        var pk = RsaPublicKey{ .n = #zero([max_limbs]u64), .e = 0, .limbs = (n.len + 7) / 8, .k = n.len };
        for (0..n.len) |i| {
            const bit = 8 * i;
            pk.n[bit / 64] |= (n[n.len - 1 - i] as u64) << ((bit % 64) as u6);
        }
        for (e) |b| pk.e = pk.e << 8 | b;
        if (pk.e < 3 or pk.e & 1 == 0) return error.unsupported_key;
        return pk;
    }

    // PKCS#1 的 RSAPublicKey：SEQUENCE { INTEGER n, INTEGER e }
    pub fn from_pkcs1_der(der: []const u8) RsaError!RsaPublicKey {
        var r = Der{ .s = der };
        var seq = Der{ .s = try r.take(0x30) };
        if (r.s.len != 0) return error.bad_encoding;
        const n = try seq.integer();
        const e = try seq.integer();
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
            for (0..n) |i| len = len << 8 | self.s[2 + i];
            at = 2 + n;
        }
        if (self.s.len - at < len) return error.bad_encoding;
        const out = self.s[at .. at + len];
        self.s = self.s[at + len ..];
        return out;
    }

    // 正的 INTEGER（去掉补的那个前导 0）
    fn integer(self: *Der) RsaError![]const u8 {
        const v = try self.take(0x02);
        if (v.len == 0 or v[0] & 0x80 != 0) return error.bad_encoding;
        return v;
    }
};

// sig^e mod n，写成 k 个字节（大端）；sig 要正好 k 个字节、小于 n
fn public_op(out: []u8, sig: []const u8, pk: *const RsaPublicKey) RsaError!void {
    if (sig.len != pk.k) return error.signature_verification_failed;
    const nl = pk.limbs;
    var s = #zero([max_limbs]u64);
    for (0..sig.len) |i| {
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
    for (0..pk.k) |i| {
        const b = 8 * i;
        out[pk.k - 1 - i] = #trunc(u8, t[b / 64] >> ((b % 64) as u6));
    }
}

// 哈希的 DigestInfo 前缀（DER，RFC 8017 第 9.2 节的注 1）
fn digest_info(comptime H: type) []const u8 {
    if (H.digest_len == 32) return "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";
    if (H.digest_len == 48) return "\x30\x41\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x02\x05\x00\x04\x30";
    return "\x30\x51\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x03\x05\x00\x04\x40";
}

// PKCS#1 v1.5：EM = 00 01 FF…FF 00 || DigestInfo || 哈希
pub fn verify_pkcs1v15(comptime H: type, sig: []const u8, digest: []const u8, pk: *const RsaPublicKey) RsaError!void {
    if (digest.len != H.digest_len) return error.signature_verification_failed;
    var em: [8 * max_limbs]u8 = undefined;
    try public_op(em[0..pk.k], sig, pk);
    const info = digest_info(H);
    const t_len = info.len + H.digest_len;
    if (pk.k < t_len + 11) return error.signature_verification_failed;
    var bad: u8 = em[0] | (em[1] ^ 1);
    const ps_end = pk.k - t_len - 1;
    for (2..ps_end) |i| bad |= em[i] ^ 0xff;
    bad |= em[ps_end];
    for (0..info.len) |i| bad |= em[ps_end + 1 + i] ^ info[i];
    for (0..H.digest_len) |i| bad |= em[pk.k - H.digest_len + i] ^ digest[i];
    if (bad != 0) return error.signature_verification_failed;
}

// MGF1（RFC 8017 附录 B.2.1）：mask 异或进 out
fn mgf1_xor(comptime H: type, out: []u8, seed: []const u8) void {
    var counter: u32 = 0;
    var done: usize = 0;
    while (done < out.len) {
        var h = H.init();
        h.update(seed);
        const c = [4]u8{ #trunc(u8, counter >> 24), #trunc(u8, counter >> 16), #trunc(u8, counter >> 8), #trunc(u8, counter) };
        h.update(&c);
        const block = h.final();
        const n = #min(out.len - done, H.digest_len);
        for (0..n) |i| out[done + i] ^= block[i];
        done += n;
        counter += 1;
    }
}

// PSS（RFC 8017 第 9.1.2 节的 EMSA-PSS-VERIFY），MGF1 用同一个哈希，盐的长度等于哈希的长度
pub fn verify_pss(comptime H: type, sig: []const u8, digest: []const u8, pk: *const RsaPublicKey) RsaError!void {
    if (digest.len != H.digest_len) return error.signature_verification_failed;
    var em_full: [8 * max_limbs]u8 = undefined;
    try public_op(em_full[0..pk.k], sig, pk);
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
    for (0..db_len) |i| db[i] = em[i];
    mgf1_xor(H, db[0..db_len], h_part);
    if (unused_bits != 0) db[0] &= 0xff >> unused_bits;
    // DB = 00…00 || 01 || 盐
    const ps_len = db_len - slen - 1;
    var bad: u8 = db[ps_len] ^ 1;
    for (0..ps_len) |i| bad |= db[i];
    if (bad != 0) return error.signature_verification_failed;
    var h = H.init();
    const zeros = #zero([8]u8);
    h.update(&zeros);
    h.update(digest);
    h.update(db[db_len - slen .. db_len]);
    const want = h.final();
    for (0..hlen) |i| bad |= want[i] ^ h_part[i];
    if (bad != 0) return error.signature_verification_failed;
}

// ---------------------------------------------------------------- 测试

import .sha2.{Sha256, Sha384};
import .kdf.{unhex};

fn rsa_case(comptime H: type, der_hex: []const u8, digest_hex: []const u8, v15_hex: []const u8, pss_hex: []const u8) !void {
    var der: [600]u8 = undefined;
    const pk = try RsaPublicKey.from_pkcs1_der(unhex(&der, der_hex));
    var digest: [H.digest_len]u8 = undefined;
    _ = unhex(&digest, digest_hex);
    var sb: [512]u8 = undefined;
    const v15 = unhex(&sb, v15_hex);
    try verify_pkcs1v15(H, v15, &digest, &pk);
    try #expect(if (verify_pss(H, v15, &digest, &pk)) |_| false else |_| true);
    var pb: [512]u8 = undefined;
    const pss = unhex(&pb, pss_hex);
    try verify_pss(H, pss, &digest, &pk);
    try #expect(if (verify_pkcs1v15(H, pss, &digest, &pk)) |_| false else |_| true);
    digest[0] ^= 1;
    try #expect(if (verify_pkcs1v15(H, v15, &digest, &pk)) |_| false else |_| true);
    try #expect(if (verify_pss(H, pss, &digest, &pk)) |_| false else |_| true);
    digest[0] ^= 1;
    pb[100] ^= 0x10;
    try #expect(if (verify_pss(H, pss, &digest, &pk)) |_| false else |_| true);
}

test "RSA 验签：PKCS#1 v1.5 和 PSS（SHA-256、SHA-384），cryptography（OpenSSL）签的验得过，换了填充、改了哈希或者签名都验不过" {
    try rsa_case(Sha256, "3082010a028201010099e0c8828c83eaf479b46992d6ceea313d16e398f89be3a35823c53914732cfb37927f460cb6fb97de2da4b69f1c0b259bc574925dab22abb76c5a72d2a940d61e0c2c977a81a88579052569c3498b9e59c2c71a6f960c4ec9d577458c294912790b0660ef9404a82d0dbde3540c2619993368ba9188179de1de6f02e6f865370b26630dab2289ea95951432be3dd7d711002d3d84cd4ecd5e1f3de3a5f455b3633c666fefffc36687638a08c02b3c9b52040ee0a7bca010b27708441a58858655fe1797d9ea1c31ae6927c889eedab822fedf342f1e3266a55c0aa2a9a02930a84b9bfaac598a8cffc66e210591bf341d6b19554246ce22e44091c371a667bd0203010001",
        "d318b749f5e628b0c97fadffbbc026aaee4abd4317dd3a6b908b0af09b315123",
        "675f41e1dcc5a060787be72c743ba10a58f8af7c4c75ab253b60a6702aa037c242ae0b79d1105afb659f90108c5070a3e4ebb6796daed6640a7863a0d63492f98f2de1ef2c65dcd5c268b48662d01cee8665aa60823106d754e00d346dc636448dd84e3f177741d49a7617d22da1929c873d0f62ab42f728b89497bd47350a464b53299ebd20bf25cf24392fd45e7c64872964aa73584deac1b176b13017c5ac8c0e8c5fade37e1c4f6a48a2e3e608eeeb1476bc3b8598f076085c06bf9c29b824b0c22de9cc0890b0a8ca3a45e3674de7f11eee665b16e677441faa6b64228248371452333b0a5a89250a6eb020e5888069b4d5d6e1d785f4e244233b1f0e9f",
        "667742cb2c45d59322d887aa77bfd9f8419f06804598170304e01ed6e12f9549e0aa6ec88f2ac69401fdb67a96c46ad4a0ca13b7f1f26d90073e4e712474f63240e816057c03d4cef1d89819a25991e27758c2d405c5f84797c1d41d09ee8c775c6abce8ec696932e3c1cce4633947d909138d86045155f2708ec814a895aea44eb9398c1a6221e4f8b019ba462578e85b6946e1e1957fe2c23bb1815f13aab249f8dad340d602cb251a0638cdc0728b0d1018ad657eb2ca7801922a5ab83977f4144dec24ca758230dc22694ea0a96d4cfd56151217d858180e23a8ae4ac257781a606d1cf75cdff9a994585f4b280be3b05f504464767bbaff1d8629fec9ab");
    try rsa_case(Sha384, "3082010a0282010100a26657630213d566b11cef30367bb4c16d26c4aa95292aaac9ccf33b64349ec82e6703715a2516da20a2765b375ea7ad9728b24e2cc016f3958d1d55ed1e513fcfb30ea74d6ad6d63f08ad6f2a9e9c9954dc47390306d1e897772fdbec1d534d7a76051c3f2e290f83f766f868bb1ca888925dfa149fe9ad14acfd9ec5e8d00d233dcb3482bba4d13639dde9dea608d74726ca0e311f73730b77d4cac9077508e51bd77313dd1a5891966dee39ed990eec0c4852aff14a051548af8dacd7ebb347d2bc1fec6cfd5da9b706b235690905365917135314c5516d6480c8e77fc2a238218b6f6fe374ce0078ae851e3d289ea59f7e38d8281f4f7e5bdb6bf624369f0203010001",
        "f0953cde72a8924388a2514ee6ce959997e6bf691bd7239a71b7935df915b016e1b3b6b701d40c9dc86b634af9cd9501",
        "8b7a4d71b5d9a09d7c047e50eb231d2be97618a341b2b78dc389f378de1ffba2b708af853b5bb4412d6dddb5bf4f20f2faaefc2fd90a15cf718679b2550445135cdc072fecd5a308fd0c2b8d099c1ae89aea7f8cb0e9566695f0347d4459cda1a08b084bcfe6d1d93b0976d78f5f6ac32256ca16b7b9d3d8ed2fed961f38a0f55ca123a121092d4fa6fe656c861e00b26fad91ce3a8953cc89e6f6398637e10b42d0a16e53e06df81b72e1bfa9621e38136f0b828bc5b3a44002be9751cd38bb02281e2839753dee21a7e5822afba7a77c3a18a73349b4b8ac02c1cb0f3878bffa5424554bb1a6e67675fa8ec778a3bfac25d8c7868b70f5f5eb582a74d9e457",
        "359ff8204e775b9966eadb6dfbae96753773b2f6e958db469fda862be62309628aa71d96c354bc3b9f39da5948594fe498ee27c944dc4f070550359e807957b16749ea2150ec8dbeaad38e8b6f3f1bb93241be46d583391036673a0caed388c35c78ffff42a7dea3060f705d3b3bfee3404ed91635ff781ffeddd815578cdca91107e563d2c6f00d6a6b2e05771393c883c18737c1af2b17e350a295523461ed802c2606ac78f1adf7bd9abd62a922979e16ff31670c49814ed7a28eac6aff5097df7783168ba4c5dc509b8bfd3554076a1e16f27c8eadcd2de5942b25acbb6127546b47e4ad3ca2ab0f9ace2822a4054072bdd6d487233651093154578a0443");
}
