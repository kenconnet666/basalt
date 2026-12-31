//*
HMAC（RFC 2104）和 HKDF（RFC 5869），对哪个哈希都行（要有 digest_len、block_len、init / update / final）；
常数时间的比较；系统的随机数（std.core.io.random_bytes）。

    const mac = Hmac(Sha256).mac(key, msg);
    const prk = Hkdf(Sha256).extract(salt, ikm);
    Hkdf(Sha256).expand(okm[0..], info, prk);
*//

import std.io;
import std.core.base64;
import std.core.bytes;
import std.core.mem;
import std.core.testing;
import std.core.text.ascii;

@also_called("hmac_sha256", "hmac_sha512", "hmac_sha1", "HmacSha256", "create_hmac")
pub const Hmac(H: type) = struct {
    pub const mac_len: usize = H.digest_len;

    inner: H,
    outer: H,

    pub fn init(key: []const u8) Self {
        var k = #zero([H.block_len]u8);
        if (key.len > H.block_len) {
            const d = H.hash(key);
            for i in [0..d.len) { k[i] = d[i]; }
        } else {
            for i in [0..key.len) { k[i] = key[i]; }
        }
        var ipad: [H.block_len]u8 = undefined;
        var opad: [H.block_len]u8 = undefined;
        for i in [0..H.block_len) {
            ipad[i] = k[i] ^ 0x36;
            opad[i] = k[i] ^ 0x5c;
        }
        var self: Self = .{ .inner = H.init(), .outer = H.init() };
        self.inner.update(&ipad);
        self.outer.update(&opad);
        return self;
    }

    pub fn update(self: *Self, data: []const u8) void {
        self.inner.update(data);
    }

    pub fn final(self: *Self) [H.digest_len]u8 {
        const d = self.inner.final();
        self.outer.update(&d);
        return self.outer.final();
    }

    /// 一次算完：const sign = crypto.Hmac(crypto.Sha256).mac(key, msg);，写成十六进制 $"{sign:x}"。
    /// 比对收到的用 timing_safe_eql，不用 ==
    @also_called("of", "sign", "hash", "digest", "compute", "authenticate")
    pub fn mac(key: []const u8, msg: []const u8) [H.digest_len]u8 {
        var m = Self.init(key);
        m.update(msg);
        return m.final();
    }
};

pub const Hkdf(H: type) = struct {
    pub const prk_len: usize = H.digest_len;

    // 从输入的密钥材料和盐提取出一个伪随机的密钥
    pub fn extract(salt: []const u8, ikm: []const u8) [H.digest_len]u8 {
        return Hmac(H).mac(salt, ikm);
    }

    // 从 prk 扩展出 out.len 个字节（最多 255 个哈希长度）
    pub fn expand(out: []u8, info: []const u8, prk: [H.digest_len]u8) void {
        var t: [H.digest_len]u8 = undefined;
        var t_len: usize = 0;
        var done: usize = 0;
        var counter: u8 = 1;
        while (done < out.len) {
            var m = Hmac(H).init(&prk);
            m.update(t[0..t_len]);
            m.update(info);
            const c = [1]u8{counter};
            m.update(&c);
            t = m.final();
            t_len = H.digest_len;
            const n = #min(out.len - done, H.digest_len);
            for i in [0..n) { out[done + i] = t[i]; }
            done += n;
            counter +%= 1;
        }
    }
};

// PBKDF2（RFC 8018，PRF 是 HMAC）：口令和盐派生 out.len 个字节（SCRAM、口令存储用）；iterations 次迭代
pub const Pbkdf2(H: type) = struct {
    pub fn derive(out: []u8, password: []const u8, salt: []const u8, iterations: u32) void {
        const base = Hmac(H).init(password); // 口令的 ipad / opad 只算一次，每次迭代拷一份
        var done: usize = 0;
        var block: u32 = 1;
        while (done < out.len) {
            var m = base;
            m.update(salt);
            const be = [4]u8{
                (block >> 24) as u8, ((block >> 16) & 0xff) as u8, ((block >> 8) & 0xff) as u8, (block & 0xff) as u8
            };
            m.update(&be);
            var u = m.final();
            var t = u;
            var i: u32 = 1;
            while (i < iterations) : (i += 1) {
                var mi = base;
                mi.update(&u);
                u = mi.final();
                for k in [0..H.digest_len) { t[k] ^= u[k]; }
            }
            const n = #min(out.len - done, H.digest_len);
            for k in [0..n) { out[done + k] = t[k]; }
            done += n;
            block += 1;
        }
    }
};

// 两段一样长、内容一样；比的时间只看长度、不看内容（比 MAC、标签用）
pub fn timing_safe_eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for i in [0..a.len) { diff |= a[i] ^ b[i]; }
    return #black_box(diff) == 0;
}

// 操作系统的密码学安全的随机数填满 buf（std.core.io.random_bytes：Windows 的 RtlGenRandom、Linux / 安卓的 getrandom、macOS 的 getentropy）
pub fn random_bytes(buf: []u8) void {
    io.random_bytes(buf);
}

/// 猜不出来的一串字：会话号、重设密码的链接、给别人看的只读地址。n 个随机字节写成网址里能直接放的字（a-z A-Z 0-9 - _），
/// 默认 24 个字节是 32 个字。从 a 分配；存进数据库的话存它的 Sha256，库漏了别人也用不了
@also_called(
    "token", "random_string", "token_urlsafe", "token_hex", "nanoid", "random_id", "session_id", "random_hex",
    "secure_random_string"
)
pub fn random_token(a: mem.Allocator, n: usize = 24) []u8 {
    const raw = mem.alloc(a, u8, n);
    defer mem.free(a, raw);
    io.random_bytes(raw);
    return base64.encode_url(mem.alloc(a, u8, (n * 4).div_ceil(3)), raw);
}

// 随机的 UUID（v4）和按时间有序的（v7，unix_ms 是现在的 Unix 毫秒），随机位用系统的密码学安全随机数
pub fn uuid_v4() bytes.Uuid {
    var r: [16]u8 = undefined;
    io.random_bytes(&r);
    return bytes.Uuid.v4(r);
}

pub fn uuid_v7(unix_ms: u64) bytes.Uuid {
    var r: [16]u8 = undefined;
    io.random_bytes(&r);
    return bytes.Uuid.v7(unix_ms, r);
}

/// 单调的 v7 生成器：记着上一个，同一毫秒里连续生成的也严格递增（Uuid.v7_after）。只给一个线程用（多线程各拿一个，或者加锁）
///     var ids = crypto.UuidV7{};
///     const id = ids.next(unix_ms);
pub const UuidV7 = struct {
    last: bytes.Uuid = bytes.Uuid.nil,

    pub fn next(self: *UuidV7, unix_ms: u64) bytes.Uuid {
        var r: [16]u8 = undefined;
        io.random_bytes(&r);
        self.last = bytes.Uuid.v7_after(self.last, unix_ms, r);
        return self.last;
    }
};

// ---------------------------------------------------------------- 测试

import .hash.sha2.{Sha224, Sha256, Sha384, Sha512};

// 测试用：十六进制解成字节，放进 buf
pub fn unhex(buf: []u8, s: []const u8) []u8 {
    for i in [0 .. s.len / 2) {
        var v: u8 = 0;
        for k in [0..2) {
            const c = s[2 * i + k];
            v = v * 16 + (if (c <= '9') c - '0' else (c | 0x20) - 'a' + 10);
        }
        buf[i] = v;
    }
    return buf[0 .. s.len / 2];
}

test "SHA-2：FIPS 180 的例子（空的、abc、448 位、一百万个 a）" {
    var b: [64]u8 = undefined;
    const empty256 = Sha256.hash("");
    try #expect(empty256[0..] == unhex(&b, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"));
    const abc256 = Sha256.hash("abc");
    try #expect(abc256[0..] == unhex(&b, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    const long256 = Sha256.hash("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq");
    try #expect(long256[0..] == unhex(&b, "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"));
    const abc224 = Sha224.hash("abc");
    try #expect(abc224[0..] == unhex(&b, "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7"));
    const abc384 = Sha384.hash("abc");
    try #expect(abc384[0..] == unhex(
        &b, "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"
    ));
    const abc512 = Sha512.hash("abc");
    try #expect(abc512[0..] == unhex(
        &b,
        "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
    ));
    const long512 = Sha512.hash("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu");
    try #expect(long512[0..] == unhex(
        &b,
        "8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aeadb6889018501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545e96e55b874be909"
    ));
    var chunk: [1000]u8 = undefined;
    for *c in &chunk { c.* = 'a'; }
    var h = Sha256.init();
    var h5 = Sha512.init();
    for _ in [0..1000) {
        h.update(&chunk);
        h5.update(chunk[0..999]);
        h5.update(chunk[0..1]);
    }
    const million256 = h.final();
    try #expect(million256[0..] == unhex(&b, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"));
    const million512 = h5.final();
    try #expect(million512[0..] == unhex(
        &b,
        "e718483d0ce769644e2e42c7bc15b4638e1f98b13b2044285632a803afa973ebde0ff244877ea60a4cb0432ce577c31beb009c5c2c49aa2e4eadb217ad8cc09b"
    ));
}

test "HMAC（RFC 4231）和 HKDF（RFC 5869）" {
    var b: [64]u8 = undefined;
    var key = #zero([131]u8);
    for *k in key[0..20] { k.* = 0x0b; }
    var mac = Hmac(Sha256).mac(key[0..20], "Hi There");
    try #expect(mac[0..] == unhex(&b, "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"));
    const mac5 = Hmac(Sha512).mac(key[0..20], "Hi There");
    try #expect(mac5[0..] == unhex(
        &b,
        "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cdedaa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854"
    ));
    for *k in &key { k.* = 0xaa; } // 比块长的密钥先哈希
    mac = Hmac(Sha256).mac(&key, "Test Using Larger Than Block-Size Key - Hash Key First");
    try #expect(mac[0..] == unhex(&b, "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"));
    var ikm: [22]u8 = undefined;
    for *k in &ikm { k.* = 0x0b; }
    var sb: [13]u8 = undefined;
    var ib: [10]u8 = undefined;
    const prk = Hkdf(Sha256).extract(unhex(&sb, "000102030405060708090a0b0c"), &ikm);
    try #expect(prk[0..] == unhex(&b, "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5"));
    var okm: [42]u8 = undefined;
    Hkdf(Sha256).expand(&okm, unhex(&ib, "f0f1f2f3f4f5f6f7f8f9"), prk);
    try #expect(okm[0..] == unhex(
        &b, "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
    ));
    try #expect(timing_safe_eql("abc", "abc") and !timing_safe_eql("abc", "abd") and !timing_safe_eql("ab", "abc"));
    var r1 = #zero([32]u8);
    var r2 = #zero([32]u8);
    random_bytes(&r1);
    random_bytes(&r2);
    try #expect(!(r1[0..] == r2[0..]));
}

test "PBKDF2-HMAC-SHA256（RFC 7914 的例子）" {
    var b: [64]u8 = undefined;
    var out: [32]u8 = undefined;
    Pbkdf2(Sha256).derive(&out, "password", "salt", 1);
    try #expect(out[0..] == unhex(&b, "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"));
    Pbkdf2(Sha256).derive(&out, "password", "salt", 4096);
    try #expect(out[0..] == unhex(&b, "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a"));
    var long: [40]u8 = undefined; // 跨两个块
    Pbkdf2(Sha256).derive(&long, "passwordPASSWORDpassword", "saltSALTsaltSALTsaltSALTsaltSALTsalt", 4096);
    try #expect(long[0..] == unhex(
        &b, "348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1c635518c7dac47e9"
    ));
}

test "random_token：长短、每次不一样、网址里能直接放" {
    const a = testing.allocator();
    var last: []u8 = mem.alloc(a, u8, 0);
    defer mem.free(a, last);
    for n in [_]usize{ 24, 24, 16, 1, 0 } {
        const t = random_token(a, n);
        try #expect(t.len == (n * 4).div_ceil(3)
            and t.all(|c| => ascii.is_alnum(c) or c in "-_")
            and (n == 0 or t != last));
        mem.free(a, last);
        last = t;
    }
}

test "UUID：系统随机数填的 v4 / v7" {
    const a = uuid_v4();
    const b = uuid_v4();
    try #expect(a.version() == 4 and !a.eq(b));
    const c = uuid_v7(1_700_000_000_000);
    try #expect(c.version() == 7);
}
