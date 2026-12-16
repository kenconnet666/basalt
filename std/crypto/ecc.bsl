//*
NIST 的素数域曲线 P-256 / P-384（a = -3 的短 Weierstrass 曲线，SEC 1 / FIPS 186-5）：ECDH（TLS 1.3 的 secp256r1 / secp384r1）、
ECDSA 验签（证书链、TLS 的 ecdsa_secp256r1_sha256 / ecdsa_secp384r1_sha384）。
域和标量都走 mont.bsl 的 Montgomery 运算；点用射影坐标和 Renes–Costello–Batina 2016 的完备公式（算法 4、6：没有例外情况，
加法、倍点不按点的值分支），标量乘每一位都加、再按位挑（常数时间）。

    const kp = try P256.KeyPair.generate();
    const shared = try P256.ecdh(kp.secret, try P256.PublicKey.from_sec1(peer_bytes));
    try P384.verify(&digest, try P384.Signature.from_der(der), public_key);
*//

import .mont.{Modulus, less};
import .kdf.{random_bytes, Hmac};
import .sha2.{Sha256, Sha384};

pub const EccError = error{ bad_encoding, not_on_curve, identity_element, signature_verification_failed };

const Fe = [6]u64;

const P256Params = struct {
    pub const limbs: usize = 4;
    pub const bytes: usize = 32;
    pub const Hash = Sha256; // RFC 6979 的 HMAC-DRBG 用的
    pub const p = [6]u64{ 0xffffffffffffffff, 0x00000000ffffffff, 0x0000000000000000, 0xffffffff00000001, 0x0000000000000000, 0x0000000000000000 };
    pub const n = [6]u64{ 0xf3b9cac2fc632551, 0xbce6faada7179e84, 0xffffffffffffffff, 0xffffffff00000000, 0x0000000000000000, 0x0000000000000000 };
    pub const b = [6]u64{ 0x3bce3c3e27d2604b, 0x651d06b0cc53b0f6, 0xb3ebbd55769886bc, 0x5ac635d8aa3a93e7, 0x0000000000000000, 0x0000000000000000 };
    pub const gx = [6]u64{ 0xf4a13945d898c296, 0x77037d812deb33a0, 0xf8bce6e563a440f2, 0x6b17d1f2e12c4247, 0x0000000000000000, 0x0000000000000000 };
    pub const gy = [6]u64{ 0xcbb6406837bf51f5, 0x2bce33576b315ece, 0x8ee7eb4a7c0f9e16, 0x4fe342e2fe1a7f9b, 0x0000000000000000, 0x0000000000000000 };
};

const P384Params = struct {
    pub const limbs: usize = 6;
    pub const bytes: usize = 48;
    pub const Hash = Sha384;
    pub const p = [6]u64{ 0x00000000ffffffff, 0xffffffff00000000, 0xfffffffffffffffe, 0xffffffffffffffff, 0xffffffffffffffff, 0xffffffffffffffff };
    pub const n = [6]u64{ 0xecec196accc52973, 0x581a0db248b0a77a, 0xc7634d81f4372ddf, 0xffffffffffffffff, 0xffffffffffffffff, 0xffffffffffffffff };
    pub const b = [6]u64{ 0x2a85c8edd3ec2aef, 0xc656398d8a2ed19d, 0x0314088f5013875a, 0x181d9c6efe814112, 0x988e056be3f82d19, 0xb3312fa7e23ee7e4 };
    pub const gx = [6]u64{ 0x3a545e3872760ab7, 0x5502f25dbf55296c, 0x59f741e082542a38, 0x6e1d3b628ba79b98, 0x8eb1c71ef320ad74, 0xaa87ca22be8b0537 };
    pub const gy = [6]u64{ 0x7a431d7c90ea0e5f, 0x0a60b1ce1d7e819d, 0xe9da3113b5f0b8c0, 0xf8f41dbd289a147c, 0x5d9e98bf9292dc29, 0x3617de4a96262c6f };
};

pub const P256 = Curve(P256Params);
pub const P384 = Curve(P384Params);

// 大端的字节 ↔ 小端的字（out 的前 limbs 个）
fn from_be(b: []const u8) Fe {
    var out = #zero(Fe);
    const limbs = b.len / 8;
    for i in [0..limbs) {
        var x: u64 = 0;
        for j in [0..8) { x = x << 8 | (b[b.len - 8 * (i + 1) + j] as u64); }
        out[i] = x;
    }
    return out;
}

fn to_be(out: []u8, x: Fe) void {
    const limbs = out.len / 8;
    for i in [0..limbs) {
        for j in [0..8) { out[out.len - 8 * (i + 1) + j] = #trunc(u8, x[i] >> ((56 - 8 * j) as u6)); }
    }
}

fn select(a: Fe, b: Fe, pick_b: u64) Fe {
    const mask = 0 -% pick_b;
    var r: Fe = undefined;
    for i in [0..6) { r[i] = (a[i] & ~mask) | (b[i] & mask); }
    return r;
}

fn is_zero(a: Fe) bool {
    var acc: u64 = 0;
    for x in a { acc |= x; }
    return acc == 0;
}

pub const Curve(C: type) = struct {
    pub const scalar_len: usize = C.bytes;
    const L: usize = C.limbs;

    // 一次运算用的两个模（域 p、阶 n）和曲线的 b（Montgomery 形式）；Modulus 里的 rr 指着这里：就地初始化
    const Ctx = struct {
        fp: Modulus,
        fq: Modulus,
        rr_p: Fe,
        rr_n: Fe,
        b: Fe,
        one: Fe, // R mod p（Montgomery 形式的 1）

        fn init(self: *Ctx) void {
            self.rr_p = #zero(Fe);
            self.rr_n = #zero(Fe);
            self.fp = Modulus.init(C.p[0..L], self.rr_p[0..L]);
            self.fq = Modulus.init(C.n[0..L], self.rr_n[0..L]);
            self.b = self.to_mont(C.b);
            var one = #zero(Fe);
            one[0] = 1;
            self.one = self.to_mont(one);
        }

        fn mul(self: *const Ctx, a: Fe, b: Fe) Fe {
            var r = #zero(Fe);
            self.fp.mul(r[0..L], a[0..L], b[0..L]);
            return r;
        }

        fn sq(self: *const Ctx, a: Fe) Fe {
            return self.mul(a, a);
        }

        fn add(self: *const Ctx, a: Fe, b: Fe) Fe {
            var r = #zero(Fe);
            self.fp.add(r[0..L], a[0..L], b[0..L]);
            return r;
        }

        fn sub(self: *const Ctx, a: Fe, b: Fe) Fe {
            var r = #zero(Fe);
            self.fp.sub(r[0..L], a[0..L], b[0..L]);
            return r;
        }

        fn dbl(self: *const Ctx, a: Fe) Fe {
            return self.add(a, a);
        }

        fn to_mont(self: *const Ctx, a: Fe) Fe {
            return self.mul(a, self.rr_p);
        }

        fn from_mont(self: *const Ctx, a: Fe) Fe {
            var one = #zero(Fe);
            one[0] = 1;
            return self.mul(a, one);
        }

        // a^e（Montgomery 形式；e 是公开的：按位平方、乘）
        fn pow(self: *const Ctx, m: *const Modulus, a: Fe, e: Fe, one: Fe) Fe {
            var r = one;
            var i: usize = L * 64;
            while (i > 0) {
                i -= 1;
                var t = #zero(Fe);
                m.mul(t[0..L], r[0..L], r[0..L]);
                r = t;
                if ((e[i / 64] >> ((i % 64) as u6)) & 1 == 1) {
                    m.mul(t[0..L], r[0..L], a[0..L]);
                    r = t;
                }
            }
            _ = self;
            return r;
        }

        fn invert(self: *const Ctx, a: Fe) Fe {
            var e = C.p;
            e[0] -= 2;
            return self.pow(&self.fp, a, e, self.one);
        }
    };

    const Point = struct {
        x: Fe,
        y: Fe,
        z: Fe,
    };

    // 算法 6（a = -3 的完备倍点）
    fn dbl(c: *const Ctx, p: Point) Point {
        var t0 = c.sq(p.x);
        const t1 = c.sq(p.y);
        var t2 = c.sq(p.z);
        var t3 = c.dbl(c.mul(p.x, p.y));
        var z3 = c.mul(p.x, p.z);
        z3 = c.add(z3, z3);
        var y3 = c.sub(c.mul(c.b, t2), z3);
        var x3 = c.dbl(y3);
        y3 = c.add(x3, y3);
        x3 = c.sub(t1, y3);
        y3 = c.add(t1, y3);
        y3 = c.mul(x3, y3);
        x3 = c.mul(x3, t3);
        t3 = c.dbl(t2);
        t2 = c.add(t2, t3);
        z3 = c.sub(c.sub(c.mul(c.b, z3), t2), t0);
        t3 = c.dbl(z3);
        z3 = c.add(z3, t3);
        t3 = c.dbl(t0);
        t0 = c.add(t3, t0);
        t0 = c.sub(t0, t2);
        t0 = c.mul(t0, z3);
        y3 = c.add(y3, t0);
        t0 = c.dbl(c.mul(p.y, p.z));
        z3 = c.mul(t0, z3);
        x3 = c.sub(x3, z3);
        z3 = c.mul(t0, t1);
        z3 = c.dbl(c.dbl(z3));
        return .{ .x = x3, .y = y3, .z = z3 };
    }

    // 算法 4（a = -3 的完备加法）
    fn add(c: *const Ctx, p: Point, q: Point) Point {
        var t0 = c.mul(p.x, q.x);
        var t1 = c.mul(p.y, q.y);
        var t2 = c.mul(p.z, q.z);
        var t3 = c.mul(c.add(p.x, p.y), c.add(q.x, q.y));
        var t4 = c.add(t0, t1);
        t3 = c.sub(t3, t4);
        t4 = c.add(p.y, p.z);
        var x3 = c.add(q.y, q.z);
        t4 = c.mul(t4, x3);
        x3 = c.add(t1, t2);
        t4 = c.sub(t4, x3);
        x3 = c.add(p.x, p.z);
        var y3 = c.add(q.x, q.z);
        x3 = c.mul(x3, y3);
        y3 = c.add(t0, t2);
        y3 = c.sub(x3, y3);
        var z3 = c.mul(c.b, t2);
        x3 = c.sub(y3, z3);
        z3 = c.dbl(x3);
        x3 = c.add(x3, z3);
        z3 = c.sub(t1, x3);
        x3 = c.add(t1, x3);
        y3 = c.mul(c.b, y3);
        t1 = c.dbl(t2);
        t2 = c.add(t1, t2);
        y3 = c.sub(c.sub(y3, t2), t0);
        t1 = c.dbl(y3);
        y3 = c.add(t1, y3);
        t1 = c.dbl(t0);
        t0 = c.add(t1, t0);
        t0 = c.sub(t0, t2);
        t1 = c.mul(t4, y3);
        t2 = c.mul(t0, y3);
        y3 = c.add(c.mul(x3, z3), t2);
        x3 = c.sub(c.mul(t3, x3), t1);
        z3 = c.add(c.mul(t4, z3), c.mul(t3, t0));
        return .{ .x = x3, .y = y3, .z = z3 };
    }

    // [k]p，k 是大端的 C.bytes 个字节（常数时间：每一位都加，再按位挑）
    fn mul_point(c: *const Ctx, p: Point, k: []const u8) Point {
        var r = Point{ .x = #zero(Fe), .y = c.one, .z = #zero(Fe) };
        for byte in k {
            var bit: u32 = 8;
            while (bit > 0) {
                bit -= 1;
                r = dbl(c, r);
                const t = add(c, r, p);
                const pick = ((byte >> (bit as u3)) & 1) as u64;
                r = .{ .x = select(r.x, t.x, pick), .y = select(r.y, t.y, pick), .z = select(r.z, t.z, pick) };
            }
        }
        return r;
    }

    fn generator(c: *const Ctx) Point {
        return .{ .x = c.to_mont(C.gx), .y = c.to_mont(C.gy), .z = c.one };
    }

    // 仿射坐标（普通形式）；无穷远点是 null
    fn affine(c: *const Ctx, p: Point) ?[2]Fe {
        if (is_zero(c.from_mont(p.z))) return null;
        const zi = c.invert(p.z);
        return .{ c.from_mont(c.mul(p.x, zi)), c.from_mont(c.mul(p.y, zi)) };
    }

    // x 在曲线上对应的 y²（Montgomery 形式）
    fn rhs(c: *const Ctx, xm: Fe) Fe {
        const x3 = c.mul(c.sq(xm), xm);
        const three_x = c.add(c.dbl(xm), xm);
        return c.add(c.sub(x3, three_x), c.b);
    }

    pub const PublicKey = struct {
        x: Fe,
        y: Fe,

        // SEC 1 的写法：04 || X || Y，或者压缩的 02 / 03 || X
        pub fn from_sec1(bytes: []const u8) EccError!PublicKey {
            var ctx: Ctx = undefined;
            ctx.init();
            if (bytes.len == 0) return error.bad_encoding;
            const x = if (bytes.len >= 1 + C.bytes) from_be(bytes[1 .. 1 + C.bytes]) else return error.bad_encoding;
            if (!less(x[0..L], C.p[0..L])) return error.bad_encoding;
            const xm = ctx.to_mont(x);
            const yy = rhs(&ctx, xm);
            if (bytes[0] == 4 and bytes.len == 1 + 2 * C.bytes) {
                const y = from_be(bytes[1 + C.bytes ..]);
                if (!less(y[0..L], C.p[0..L])) return error.bad_encoding;
                const ym = ctx.to_mont(y);
                const d = ctx.from_mont(ctx.sub(ctx.sq(ym), yy));
                if (!is_zero(d)) return error.not_on_curve;
                return .{ .x, .y };
            }
            if ((bytes[0] == 2 or bytes[0] == 3) and bytes.len == 1 + C.bytes) {
                // p ≡ 3 (mod 4)：√a = a^((p+1)/4)
                var e = C.p;
                var carry: u64 = 1;
                for i in [0..L) {
                    const s = (e[i] as u128) + (carry as u128);
                    e[i] = #trunc(u64, s);
                    carry = #trunc(u64, s >> 64);
                }
                for i in [0..L) { e[i] = (e[i] >> 2) | (if (i + 1 < L) e[i + 1] << 62 else carry << 62); }
                var ym = ctx.pow(&ctx.fp, yy, e, ctx.one);
                const d = ctx.from_mont(ctx.sub(ctx.sq(ym), yy));
                if (!is_zero(d)) return error.not_on_curve;
                var y = ctx.from_mont(ym);
                if ((y[0] & 1) != ((bytes[0] & 1) as u64)) {
                    ym = ctx.sub(#zero(Fe), ym);
                    y = ctx.from_mont(ym);
                }
                return .{ .x, .y };
            }
            return error.bad_encoding;
        }

        // 04 || X || Y
        pub fn to_sec1(self: *const PublicKey, out: *[1 + 2 * C.bytes]u8) void {
            out[0] = 4;
            to_be(out[1 .. 1 + C.bytes], self.x);
            to_be(out[1 + C.bytes ..], self.y);
        }
    };

    pub const KeyPair = struct {
        secret: [C.bytes]u8,
        public_key: PublicKey,

        // 秘密是 [1, n-1] 里的数（大端）
        pub fn from_secret(secret: [C.bytes]u8) EccError!KeyPair {
            const k = from_be(&secret);
            if (is_zero(k) or !less(k[0..L], C.n[0..L])) return error.bad_encoding;
            var ctx: Ctx = undefined;
            ctx.init();
            const p = affine(&ctx, mul_point(&ctx, generator(&ctx), &secret)) orelse return error.identity_element;
            return .{ .secret, .public_key = .{ .x = p[0], .y = p[1] } };
        }

        // 随机的（系统的随机数，不在范围里就重抽）
        pub fn generate() KeyPair {
            while (true) {
                var s: [C.bytes]u8 = undefined;
                random_bytes(&s);
                if (KeyPair.from_secret(s)) |kp| return kp else |_| {}
            }
        }

        // ECDSA 签名（FIPS 186-5 第 6.4.1 节）：digest 是消息的哈希（比阶长的取左边的）；k 照 RFC 6979 从私钥和哈希确定地生成
        // （同一个消息同一个签名，不靠随机数的质量）；k 的标量乘、求逆都是常数时间
        pub fn sign(self: *const KeyPair, digest: []const u8) Signature {
            var ctx: Ctx = undefined;
            ctx.init();
            var eb = #zero([C.bytes]u8);
            const take = #min(digest.len, C.bytes);
            for i in [0..take) { eb[C.bytes - take + i] = digest[i]; }
            var e = from_be(&eb);
            ctx.fq.reduce(e[0..L], e[0..L]);
            var eo: [C.bytes]u8 = undefined;
            to_be(&eo, e);
            var drbg = Rfc6979.init(&self.secret, &eo);
            const d = from_be(&self.secret);
            while (true) {
                const kb = drbg.next();
                const k = from_be(&kb);
                if (is_zero(k) or !less(k[0..L], C.n[0..L])) continue;
                const big_r = affine(&ctx, mul_point(&ctx, generator(&ctx), &kb)) orelse continue;
                var r = big_r[0];
                if (!less(r[0..L], C.n[0..L])) {
                    var borrow: u64 = 0;
                    for i in [0..L) {
                        const x = (r[i] as u128) -% (C.n[i] as u128) -% (borrow as u128);
                        r[i] = #trunc(u64, x);
                        borrow = #trunc(u64, x >> 127);
                    }
                }
                if (is_zero(r)) continue;
                // s = k⁻¹ (e + r·d) mod n（Montgomery 形式里算；k⁻¹ = k^(n-2)，指数是公开的、走完所有位）
                var one_n = #zero(Fe);
                one_n[0] = 1;
                var one_nm = #zero(Fe);
                ctx.fq.mul(one_nm[0..L], one_n[0..L], ctx.rr_n[0..L]);
                var km = #zero(Fe);
                ctx.fq.mul(km[0..L], k[0..L], ctx.rr_n[0..L]);
                var nm2 = C.n;
                nm2[0] -= 2;
                const kinv_m = ctx.pow(&ctx.fq, km, nm2, one_nm); // k⁻¹·R
                var rd = #zero(Fe);
                ctx.fq.mod_mul(rd[0..L], r[0..L], d[0..L]); // r·d
                var sum = #zero(Fe);
                ctx.fq.add(sum[0..L], e[0..L], rd[0..L]);
                var s_val = #zero(Fe);
                ctx.fq.mul(s_val[0..L], sum[0..L], kinv_m[0..L]); // (e + r·d)·k⁻¹
                if (is_zero(s_val)) continue;
                var sig: Signature = undefined;
                to_be(&sig.r, r);
                to_be(&sig.s, s_val);
                return sig;
            }
        }
    };

    // RFC 6979 第 3.2 节：HMAC-DRBG，种子是私钥和哈希（都是 C.bytes 个字节的大端）
    const Rfc6979 = struct {
        k: [C.Hash.digest_len]u8,
        v: [C.Hash.digest_len]u8,

        fn init(x: *const [C.bytes]u8, h: *const [C.bytes]u8) Rfc6979 {
            var self: Rfc6979 = undefined;
            for i in [0..C.Hash.digest_len) {
                self.v[i] = 1;
                self.k[i] = 0;
            }
            for sep in ([_]u8{ 0, 1 }) {
                var m = Hmac(C.Hash).init(&self.k);
                m.update(&self.v);
                const b = [1]u8{sep};
                m.update(&b);
                m.update(x);
                m.update(h);
                self.k = m.final();
                Hmac(C.Hash).create(&self.v, &self.v, &self.k);
            }
            return self;
        }

        // 下一个候选的 k（C.bytes 个字节；不在 [1, n-1] 里的调用方丢掉再要）
        fn next(self: *Rfc6979) [C.bytes]u8 {
            var t: [C.bytes]u8 = undefined;
            var got: usize = 0;
            while (got < C.bytes) {
                Hmac(C.Hash).create(&self.v, &self.v, &self.k);
                const n = #min(C.bytes - got, C.Hash.digest_len);
                for i in [0..n) { t[got + i] = self.v[i]; }
                got += n;
            }
            // 下一次要的时候先换 K、V（RFC 6979 第 3.2 节的 h.3 最后一步）
            var m = Hmac(C.Hash).init(&self.k);
            m.update(&self.v);
            const z = [1]u8{0};
            m.update(&z);
            self.k = m.final();
            Hmac(C.Hash).create(&self.v, &self.v, &self.k);
            return t;
        }
    };

    // ECDH：[secret]peer 的 x 坐标（大端）
    pub fn ecdh(secret: [C.bytes]u8, peer: PublicKey) EccError![C.bytes]u8 {
        var ctx: Ctx = undefined;
        ctx.init();
        const q = Point{ .x = ctx.to_mont(peer.x), .y = ctx.to_mont(peer.y), .z = ctx.one };
        const p = affine(&ctx, mul_point(&ctx, q, &secret)) orelse return error.identity_element;
        var out: [C.bytes]u8 = undefined;
        to_be(&out, p[0]);
        return out;
    }

    pub const Signature = struct {
        r: [C.bytes]u8,
        s: [C.bytes]u8,

        // DER 写法（TLS 的 CertificateVerify、证书里的签名），写进 out（最多 2 * C.bytes + 9 个字节），返回写了的那段
        pub fn to_der(self: *const Signature, out: []u8) []u8 {
            var body: [2 * C.bytes + 6]u8 = undefined;
            var n: usize = 0;
            for x in ([_]*const [C.bytes]u8{ &self.r, &self.s }) {
                var v: []const u8 = x;
                while (v.len > 1 and v[0] == 0) v = v[1..];
                const pad: usize = if (v[0] & 0x80 != 0) 1 else 0;
                body[n] = 0x02;
                body[n + 1] = #trunc(u8, v.len + pad);
                n += 2;
                if (pad == 1) {
                    body[n] = 0;
                    n += 1;
                }
                for i in [0..v.len) { body[n + i] = v[i]; }
                n += v.len;
            }
            var o: usize = 0;
            out[0] = 0x30;
            if (n >= 0x80) {
                out[1] = 0x81;
                out[2] = #trunc(u8, n);
                o = 3;
            } else {
                out[1] = #trunc(u8, n);
                o = 2;
            }
            for i in [0..n) { out[o + i] = body[i]; }
            return out[0 .. o + n];
        }

        // DER：SEQUENCE { INTEGER r, INTEGER s }（严格的 DER：长度最短、整数不多前导 0）
        pub fn from_der(der: []const u8) EccError!Signature {
            if (der.len < 8 or der[0] != 0x30) return error.bad_encoding;
            var pos: usize = 2;
            if (der[1] & 0x80 != 0) {
                if (der[1] != 0x81 or der[2] < 0x80) return error.bad_encoding;
                if ((der[2] as usize) != der.len - 3) return error.bad_encoding;
                pos = 3;
            } else if ((der[1] as usize) != der.len - 2) {
                return error.bad_encoding;
            }
            var sig: Signature = undefined;
            pos = der_int(der, pos, &sig.r) catch |err| return err;
            pos = der_int(der, pos, &sig.s) catch |err| return err;
            if (pos != der.len) return error.bad_encoding;
            return sig;
        }
    };

    fn der_int(der: []const u8, pos: usize, out: *[C.bytes]u8) EccError!usize {
        if (pos + 2 > der.len or der[pos] != 0x02) return error.bad_encoding;
        const n = der[pos + 1] as usize;
        const start = pos + 2;
        if (n == 0 or n > 0x7f or start + n > der.len) return error.bad_encoding;
        var v = der[start .. start + n];
        if (v[0] & 0x80 != 0) return error.bad_encoding; // 负数
        if (v.len > 1 and v[0] == 0 and v[1] & 0x80 == 0) return error.bad_encoding; // 多余的前导 0
        if (v[0] == 0) v = v[1..];
        if (v.len > C.bytes) return error.bad_encoding;
        for *b in out { b.* = 0; }
        for i in [0..v.len) { out[C.bytes - v.len + i] = v[i]; }
        return start + n;
    }

    // ECDSA 验签（FIPS 186-5 第 6.4.2 节）：digest 是消息的哈希（比阶长的取左边的）
    pub fn verify(digest: []const u8, sig: Signature, pk: PublicKey) EccError!void {
        var ctx: Ctx = undefined;
        ctx.init();
        const r = from_be(&sig.r);
        const s = from_be(&sig.s);
        if (is_zero(r) or is_zero(s) or !less(r[0..L], C.n[0..L]) or !less(s[0..L], C.n[0..L])) return error.signature_verification_failed;
        // e：哈希的左边 C.bytes 个字节（短的前面补 0），模 n
        var eb = #zero([C.bytes]u8);
        const take = #min(digest.len, C.bytes);
        for i in [0..take) { eb[C.bytes - take + i] = digest[i]; }
        var e = from_be(&eb);
        ctx.fq.reduce(e[0..L], e[0..L]);
        // w = s⁻¹ = s^(n-2) mod n（Montgomery 形式里算）
        var one_n = #zero(Fe);
        one_n[0] = 1;
        var one_nm = #zero(Fe);
        ctx.fq.mul(one_nm[0..L], one_n[0..L], ctx.rr_n[0..L]);
        var sm = #zero(Fe);
        ctx.fq.mul(sm[0..L], s[0..L], ctx.rr_n[0..L]);
        var nm2 = C.n;
        nm2[0] -= 2;
        const wm = ctx.pow(&ctx.fq, sm, nm2, one_nm); // s⁻¹·R
        var u1 = #zero(Fe);
        var u2 = #zero(Fe);
        ctx.fq.mul(u1[0..L], e[0..L], wm[0..L]); // e·s⁻¹
        ctx.fq.mul(u2[0..L], r[0..L], wm[0..L]);
        var u1b: [C.bytes]u8 = undefined;
        var u2b: [C.bytes]u8 = undefined;
        to_be(&u1b, u1);
        to_be(&u2b, u2);
        const q = Point{ .x = ctx.to_mont(pk.x), .y = ctx.to_mont(pk.y), .z = ctx.one };
        const big_r = add(&ctx, mul_point(&ctx, generator(&ctx), &u1b), mul_point(&ctx, q, &u2b));
        const xy = affine(&ctx, big_r) orelse return error.signature_verification_failed;
        var x = xy[0];
        // x mod n（x < p，p 和 n 差不多大：减一次就够）
        if (!less(x[0..L], C.n[0..L])) {
            var borrow: u64 = 0;
            for i in [0..L) {
                const d = (x[i] as u128) -% (C.n[i] as u128) -% (borrow as u128);
                x[i] = #trunc(u64, d);
                borrow = #trunc(u64, d >> 127);
            }
        }
        var diff: u64 = 0;
        for i in [0..L) { diff |= x[i] ^ r[i]; }
        if (diff != 0) return error.signature_verification_failed;
    }
};

// ---------------------------------------------------------------- 测试

import .kdf.{unhex};

// 一条曲线：从固定的秘密推出公钥、和对方（压缩的公钥）做 ECDH、验 OpenSSL 的签名，改了的签名验不过
fn check_curve(K: type, apub: []const u8, bpub_c: []const u8, shared: []const u8, digest: []const u8, sig_der: []const u8, b_first: u8) anyerror!void {
    var buf: [256]u8 = undefined;
    var sa: [K.scalar_len]u8 = undefined;
    var sb: [K.scalar_len]u8 = undefined;
    for i in [0..K.scalar_len) {
        sa[i] = #trunc(u8, i + 1);
        sb[i] = #trunc(u8, i + b_first);
    }
    const ka = K.KeyPair.from_secret(sa) catch |err| return err;
    var enc: [1 + 2 * K.scalar_len]u8 = undefined;
    ka.public_key.to_sec1(&enc);
    #expect(enc[0..] == unhex(&buf, apub)) catch |err| return err;
    var cb: [1 + K.scalar_len]u8 = undefined;
    _ = unhex(&cb, bpub_c);
    const bp = K.PublicKey.from_sec1(&cb) catch |err| return err; // 压缩的点要开方
    const kb = K.KeyPair.from_secret(sb) catch |err| return err;
    var enc_b: [1 + 2 * K.scalar_len]u8 = undefined;
    var enc_b2: [1 + 2 * K.scalar_len]u8 = undefined;
    bp.to_sec1(&enc_b);
    kb.public_key.to_sec1(&enc_b2);
    #expect(enc_b[0..] == enc_b2[0..]) catch |err| return err;
    const s1 = K.ecdh(sa, bp) catch |err| return err;
    const s2 = K.ecdh(sb, K.PublicKey.from_sec1(&enc) catch |err| return err) catch |err| return err;
    #expect(s1[0..] == unhex(&buf, shared) and s1[0..] == s2[0..]) catch |err| return err;
    var db: [64]u8 = undefined;
    const d = unhex(&db, digest);
    var sigb: [128]u8 = undefined;
    const sig = K.Signature.from_der(unhex(&sigb, sig_der)) catch |err| return err;
    K.verify(d, sig, ka.public_key) catch |err| return err;
    #expect(if (K.verify(d, sig, kb.public_key)) |_| false else |_| true) catch |err| return err;
    db[3] ^= 1;
    #expect(if (K.verify(d, sig, ka.public_key)) |_| false else |_| true) catch |err| return err;
    // 不在曲线上的点
    enc[^1] ^= 1;
    #expect(if (K.PublicKey.from_sec1(&enc)) |_| false else |_| true) catch |err| return err;
}

test "P-256 / P-384：公钥、ECDH、压缩的点、ECDSA 验签和 cryptography（OpenSSL）一样；不在曲线上的点、改了的签名报错" {
    check_curve(P256, "04515c3d6eb9e396b904d3feca7f54fdcd0cc1e997bf375dca515ad0a6c3b4035f4536be3a50f318fbf9a5475902a221502bef0d57e08c53b2cc0a56f17d9f9354",
        "0368ec7cf08cd4106e43b14de895426522bd0a45150c027e45c7953434d747e7ba", "ec559d31e54c6c292383fef21cd1747c331ffc66548e52b56d3588d06c992682",
        "b3ecd488984f0dc5e376ad743f9240cb75e6f4f2367face8c46109a1edf7d2ff",
        "30460221009f492b537f5440cf300dbc1fbd14996bbbc50619cd5e943fdd26c41c2e604744022100958166792c390041fcb712676d1553f0bf978028749b54d137e034c4bd3c7f15", 0x40) catch |err| return err;
    check_curve(P384, "04c76f2283dda95cd49b0ed9e733d2904474e37216f124e13d2c9ab4cf01021c49ad9cabb3d0b97499aef2f0ab313fa02826bc1f83451b5c8962a75caff73588d4400a6296436154fb343c393e91048a6c7bcbadc83cd8a5f26feae883156f92a1",
        "020f3b4e71292f2de3a7c7befb785008417858f3cffe8192345e11735f4e75ed8a20218bddfd9c6656943b2db8cabf2e40",
        "d278922c138f3541e24e81a4a1ba00b99733b286a290532a2bee9b9bc066549bf57af9350203250ed2bff98029bfe206",
        "4eed9acf75b33a6dc4afecb73a3c7e15f11a7868d584a274240abff15af1f2f5422333fa0822ad325832c4397e9a4917",
        "3065023041ed173b800fcc3a7a36678844ae11be7ca2dc94edb070372a9edc7ec001ecc9823e01b98d5b6b2951ace06a3d96ccd6023100fb66a26677f4554b91df5752905c50c5ac6930e5fd1f9f7c17c8a30fbb990a7f80ee945b7bfc58a3e187126bbacded62", 0x40) catch |err| return err;
}

// RFC 6979 附录 A.2.5 / A.2.6 的例子（"sample"）：确定的 k 给出一样的签名，DER 一样，自己验得过
fn check_sign(K: type, secret_hex: []const u8, digest_hex: []const u8, der_hex: []const u8) anyerror!void {
    var sk: [K.scalar_len]u8 = undefined;
    _ = unhex(&sk, secret_hex);
    const kp = K.KeyPair.from_secret(sk) catch |err| return err;
    var db: [64]u8 = undefined;
    const d = unhex(&db, digest_hex);
    const sig = kp.sign(d);
    var out: [128]u8 = undefined;
    var want: [128]u8 = undefined;
    #expect(sig.to_der(&out) == unhex(&want, der_hex)) catch |err| return err;
    K.verify(d, sig, kp.public_key) catch |err| return err;
}

test "ECDSA 签名：RFC 6979 的确定性 k（P-256 / SHA-256、P-384 / SHA-384）和 cryptography 一样" {
    check_sign(P256, "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721", "af2bdbe1aa9b6ec1e2ade1d694f41fc71a831d0268e9891562113d8a62add1bf",
        "3046022100efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716022100f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8") catch |err| return err;
    check_sign(P384, "6b9d3dad2e1b8c1c05b19875b6659f4de23c3b667bf297ba9aa47740787137d896d5724e4c70a825f872c9ea60d2edf5", "9a9083505bc92276aec4be312696ef7bf3bf603f4bbd381196a029f340585312313bca4a9b5b890efee42c77b1ee25fe",
        "306602310094edbb92a5ecb8aad4736e56c691916b3f88140666ce9fa73d64c4ea95ad133c81a648152e44acf96e36dd1e80fabe4602310099ef4aeb15f178cea1fe40db2603138f130e740a19624526203b6351d0a3a94fa329c145786e679e7b82c71a38628ac8") catch |err| return err;
}
