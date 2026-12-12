//*
HMAC（RFC 2104）和 HKDF（RFC 5869），对哪个哈希都行（要有 digest_len、block_len、init / update / final）；
常数时间的比较；系统的随机数（Windows 的 RtlGenRandom、Linux 的 getrandom）。

    var mac: [32]u8 = undefined;
    Hmac(Sha256).create(&mac, msg, key);
    const prk = Hkdf(Sha256).extract(salt, ikm);
    Hkdf(Sha256).expand(okm[0..], info, prk);
*//

import builtin;

pub const Hmac(H: type) = struct {
    pub const mac_len: usize = H.digest_len;

    inner: H,
    outer: H,

    pub fn init(key: []const u8) Self {
        var k = #zero([H.block_len]u8);
        if (key.len > H.block_len) {
            const d = H.hash(key);
            for (0..d.len) |i| k[i] = d[i];
        } else {
            for (0..key.len) |i| k[i] = key[i];
        }
        var ipad: [H.block_len]u8 = undefined;
        var opad: [H.block_len]u8 = undefined;
        for (0..H.block_len) |i| {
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

    // 一次算完
    pub fn create(out: *[H.digest_len]u8, msg: []const u8, key: []const u8) void {
        var m = Self.init(key);
        m.update(msg);
        out.* = m.final();
    }
};

pub const Hkdf(H: type) = struct {
    pub const prk_len: usize = H.digest_len;

    // 从输入的密钥材料和盐提取出一个伪随机的密钥
    pub fn extract(salt: []const u8, ikm: []const u8) [H.digest_len]u8 {
        var prk: [H.digest_len]u8 = undefined;
        Hmac(H).create(&prk, ikm, salt);
        return prk;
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
            for (0..n) |i| out[done + i] = t[i];
            done += n;
            counter +%= 1;
        }
    }
};

// 两段一样长、内容一样；比的时间只看长度、不看内容（比 MAC、标签用）
pub fn timing_safe_eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (0..a.len) |i| diff |= a[i] ^ b[i];
    return #black_box(diff) == 0;
}

@link_name("SystemFunction036") extern fn RtlGenRandom(buf: [*]u8, len: u32) u8;
extern fn getrandom(buf: [*]u8, len: usize, flags: u32) isize;

// 操作系统的密码学安全的随机数填满 buf（拿不到就停：没有随机数什么都不安全）
pub fn random_bytes(buf: []u8) void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = #min(buf.len - done, 1 << 20);
        if (builtin.os == .windows) {
            if (RtlGenRandom(buf.ptr + done, n as u32) == 0) #panic("std.crypto: RtlGenRandom failed");
            done += n;
        } else {
            const got = getrandom(buf.ptr + done, n, 0);
            if (got < 0) continue; // 被信号打断（EINTR）
            done += got as usize;
        }
    }
}

// ---------------------------------------------------------------- 测试

import .sha2.{Sha224, Sha256, Sha384, Sha512};

// 测试用：十六进制解成字节，放进 buf
pub fn unhex(buf: []u8, s: []const u8) []u8 {
    for (0 .. s.len / 2) |i| {
        var v: u8 = 0;
        for (0..2) |k| {
            const c = s[2 * i + k];
            v = v * 16 + (if (c <= '9') c - '0' else (c | 0x20) - 'a' + 10);
        }
        buf[i] = v;
    }
    return buf[0 .. s.len / 2];
}

test "SHA-2：FIPS 180 的例子（空的、abc、448 位、一百万个 a）" {
    var b: [64]u8 = undefined;
    {
        const d = Sha256.hash("");
        try #expect(d[0..] == unhex(&b, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"));
    }
    {
        const d = Sha256.hash("abc");
        try #expect(d[0..] == unhex(&b, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    }
    {
        const d = Sha256.hash("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq");
        try #expect(d[0..] == unhex(&b, "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"));
    }
    {
        const d = Sha224.hash("abc");
        try #expect(d[0..] == unhex(&b, "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7"));
    }
    {
        const d = Sha384.hash("abc");
        try #expect(d[0..] == unhex(&b, "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"));
    }
    {
        const d = Sha512.hash("abc");
        try #expect(d[0..] == unhex(&b, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"));
    }
    {
        const d = Sha512.hash("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu");
        try #expect(d[0..] == unhex(&b, "8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aeadb6889018501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545e96e55b874be909"));
    }
    var chunk: [1000]u8 = undefined;
    for (&chunk) |*c| c.* = 'a';
    var h = Sha256.init();
    var h5 = Sha512.init();
    for (0..1000) |_| {
        h.update(&chunk);
        h5.update(chunk[0..999]);
        h5.update(chunk[0..1]);
    }
    {
        const d = h.final();
        try #expect(d[0..] == unhex(&b, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"));
    }
    {
        const d = h5.final();
        try #expect(d[0..] == unhex(&b, "e718483d0ce769644e2e42c7bc15b4638e1f98b13b2044285632a803afa973ebde0ff244877ea60a4cb0432ce577c31beb009c5c2c49aa2e4eadb217ad8cc09b"));
    }
}

test "HMAC（RFC 4231）和 HKDF（RFC 5869）" {
    var b: [64]u8 = undefined;
    var key = #zero([131]u8);
    for (key[0..20]) |*k| k.* = 0x0b;
    var mac: [32]u8 = undefined;
    Hmac(Sha256).create(&mac, "Hi There", key[0..20]);
    try #expect(mac[0..] == unhex(&b, "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"));
    var mac5: [64]u8 = undefined;
    Hmac(Sha512).create(&mac5, "Hi There", key[0..20]);
    try #expect(mac5[0..] == unhex(&b, "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cdedaa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854"));
    for (&key) |*k| k.* = 0xaa; // 比块长的密钥先哈希
    Hmac(Sha256).create(&mac, "Test Using Larger Than Block-Size Key - Hash Key First", &key);
    try #expect(mac[0..] == unhex(&b, "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"));
    var ikm: [22]u8 = undefined;
    for (&ikm) |*k| k.* = 0x0b;
    var sb: [13]u8 = undefined;
    var ib: [10]u8 = undefined;
    const prk = Hkdf(Sha256).extract(unhex(&sb, "000102030405060708090a0b0c"), &ikm);
    try #expect(prk[0..] == unhex(&b, "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5"));
    var okm: [42]u8 = undefined;
    Hkdf(Sha256).expand(&okm, unhex(&ib, "f0f1f2f3f4f5f6f7f8f9"), prk);
    try #expect(okm[0..] == unhex(&b, "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"));
    try #expect(timing_safe_eql("abc", "abc") and !timing_safe_eql("abc", "abd") and !timing_safe_eql("ab", "abc"));
    var r1 = #zero([32]u8);
    var r2 = #zero([32]u8);
    random_bytes(&r1);
    random_bytes(&r2);
    try #expect(!(r1[0..] == r2[0..]));
}
