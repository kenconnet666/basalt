//*
Curve25519：X25519 的密钥交换（RFC 7748）和 Ed25519 的签名（RFC 8032）。
域 p = 2^255 - 19 的元素拆成 5 个 51 位（乘的时候进 u128，同 curve25519-donna / Go 的 edwards25519）；
Edwards 曲线的点用扩展坐标 (X:Y:Z:T)；标量模 L 走 mont.bsl。碰到秘密的（X25519 的阶梯、签名时的标量乘）都按常数时间写，
验签只碰公开的数据。

    const pub = X25519.public_key(secret);
    const shared = try X25519.shared(secret, their_pub);      // 结果全 0 是 error.identity_element（TLS 要查）
    const kp = Ed25519.KeyPair.from_seed(seed);
    const sig = kp.sign(msg);
    try Ed25519.verify(sig, msg, kp.public_key);              // 不对是 error.signature_verification_failed
*//

import .sha2.{Sha512};
import .mont.{Modulus, limbs_le, bytes_le, less};

const Fe = [5]u64;
const mask51: u64 = (1 << 51) - 1;

fn le64(b: []const u8) u64 {
    var x: u64 = 0;
    for j in [0..8) { x |= (b[j] as u64) << ((8 * j) as u6); }
    return x;
}

fn fe_from_bytes(b: *const [32]u8) Fe {
    const x0 = le64(b[0..8]);
    const x1 = le64(b[8..16]);
    const x2 = le64(b[16..24]);
    const x3 = le64(b[24..32]);
    return .{ x0 & mask51, (x0 >> 51 | x1 << 13) & mask51, (x1 >> 38 | x2 << 26) & mask51, (x2 >> 25 | x3 << 39) & mask51, (x3 >> 12) & mask51 };
}

// 进位：每个字回到 51 位附近（最高的进位乘 19 回到最低）
fn carry(f: Fe) Fe {
    var r = f;
    var c = r[0] >> 51;
    r[0] &= mask51;
    r[1] += c;
    c = r[1] >> 51;
    r[1] &= mask51;
    r[2] += c;
    c = r[2] >> 51;
    r[2] &= mask51;
    r[3] += c;
    c = r[3] >> 51;
    r[3] &= mask51;
    r[4] += c;
    c = r[4] >> 51;
    r[4] &= mask51;
    r[0] += c * 19;
    return r;
}

// 化到 [0, p)、写成 32 个字节
fn fe_to_bytes(f: Fe) [32]u8 {
    var t = carry(carry(f));
    // t ≥ p 时 t + 19 会进到 2^255
    var q = (t[0] + 19) >> 51;
    q = (t[1] + q) >> 51;
    q = (t[2] + q) >> 51;
    q = (t[3] + q) >> 51;
    q = (t[4] + q) >> 51;
    t[0] += 19 * q;
    var c = t[0] >> 51;
    t[0] &= mask51;
    t[1] += c;
    c = t[1] >> 51;
    t[1] &= mask51;
    t[2] += c;
    c = t[2] >> 51;
    t[2] &= mask51;
    t[3] += c;
    c = t[3] >> 51;
    t[3] &= mask51;
    t[4] += c;
    t[4] &= mask51;
    var out: [32]u8 = undefined;
    const w = [4]u64{ t[0] | t[1] << 51, t[1] >> 13 | t[2] << 38, t[2] >> 26 | t[3] << 25, t[3] >> 39 | t[4] << 12 };
    for i in [0..4) {
        for j in [0..8) { out[8 * i + j] = #trunc(u8, w[i] >> ((8 * j) as u6)); }
    }
    return out;
}

fn fe_add(a: Fe, b: Fe) Fe {
    return carry(.{ a[0] + b[0], a[1] + b[1], a[2] + b[2], a[3] + b[3], a[4] + b[4] });
}

// a + 2p - b（各字都是正的）
fn fe_sub(a: Fe, b: Fe) Fe {
    return carry(.{ (a[0] + 0xfffffffffffda) - b[0], (a[1] + 0xffffffffffffe) - b[1], (a[2] + 0xffffffffffffe) - b[2], (a[3] + 0xffffffffffffe) - b[3], (a[4] + 0xffffffffffffe) - b[4] });
}

fn fe_neg(a: Fe) Fe {
    return fe_sub(.{ 0, 0, 0, 0, 0 }, a);
}

fn fe_mul(a: Fe, b: Fe) Fe {
    const b1 = b[1] * 19;
    const b2 = b[2] * 19;
    const b3 = b[3] * 19;
    const b4 = b[4] * 19;
    const a0 = a[0] as u128;
    const a1 = a[1] as u128;
    const a2 = a[2] as u128;
    const a3 = a[3] as u128;
    const a4 = a[4] as u128;
    var r0 = a0 * b[0] + a1 * b4 + a2 * b3 + a3 * b2 + a4 * b1;
    var r1 = a0 * b[1] + a1 * b[0] + a2 * b4 + a3 * b3 + a4 * b2;
    var r2 = a0 * b[2] + a1 * b[1] + a2 * b[0] + a3 * b4 + a4 * b3;
    var r3 = a0 * b[3] + a1 * b[2] + a2 * b[1] + a3 * b[0] + a4 * b4;
    var r4 = a0 * b[4] + a1 * b[3] + a2 * b[2] + a3 * b[1] + a4 * b[0];
    r1 += r0 >> 51;
    r2 += r1 >> 51;
    r3 += r2 >> 51;
    r4 += r3 >> 51;
    const c = #trunc(u64, r4 >> 51);
    var out = Fe{ #trunc(u64, r0) & mask51, #trunc(u64, r1) & mask51, #trunc(u64, r2) & mask51, #trunc(u64, r3) & mask51, #trunc(u64, r4) & mask51 };
    out[0] += c * 19;
    return carry(out);
}

fn fe_sq(a: Fe) Fe {
    return fe_mul(a, a);
}

fn fe_sqn(a: Fe, n: u32) Fe {
    var r = a;
    for _ in [0..n) { r = fe_sq(r); }
    return r;
}

fn fe_mul_small(a: Fe, k: u64) Fe {
    var r: [5]u128 = undefined;
    for i in [0..5) { r[i] = (a[i] as u128) * k; }
    for i in [0..4) {
        r[i + 1] += r[i] >> 51;
        r[i] &= mask51;
    }
    const c = #trunc(u64, r[4] >> 51);
    var out = Fe{ #trunc(u64, r[0]), #trunc(u64, r[1]), #trunc(u64, r[2]), #trunc(u64, r[3]), #trunc(u64, r[4]) & mask51 };
    out[0] += c * 19;
    return carry(out);
}

// z^(2^250 - 1) 和 z^11（求逆、开方共用的加法链）
fn fe_pow_chain(z: Fe, z11: *Fe) Fe {
    const z2 = fe_sq(z);
    const z9 = fe_mul(fe_sqn(z2, 2), z);
    z11.* = fe_mul(z9, z2);
    const z_5_0 = fe_mul(fe_sq(z11.*), z9); // 2^5 - 1
    const z_10_0 = fe_mul(fe_sqn(z_5_0, 5), z_5_0);
    const z_20_0 = fe_mul(fe_sqn(z_10_0, 10), z_10_0);
    const z_40_0 = fe_mul(fe_sqn(z_20_0, 20), z_20_0);
    const z_50_0 = fe_mul(fe_sqn(z_40_0, 10), z_10_0);
    const z_100_0 = fe_mul(fe_sqn(z_50_0, 50), z_50_0);
    const z_200_0 = fe_mul(fe_sqn(z_100_0, 100), z_100_0);
    return fe_mul(fe_sqn(z_200_0, 50), z_50_0); // 2^250 - 1
}

// z^(p - 2) = z⁻¹（z = 0 时是 0）
fn fe_invert(z: Fe) Fe {
    var z11: Fe = undefined;
    const t = fe_pow_chain(z, &z11);
    return fe_mul(fe_sqn(t, 5), z11);
}

// z^((p - 5) / 8)
fn fe_pow22523(z: Fe) Fe {
    var z11: Fe = undefined;
    const t = fe_pow_chain(z, &z11);
    return fe_mul(fe_sqn(t, 2), z);
}

fn fe_eq(a: Fe, b: Fe) bool {
    const x = fe_to_bytes(a);
    const y = fe_to_bytes(b);
    var d: u8 = 0;
    for i in [0..32) { d |= x[i] ^ y[i]; }
    return d == 0;
}

fn fe_is_negative(a: Fe) u64 {
    return fe_to_bytes(a)[0] & 1;
}

// swap 是 1 时交换（常数时间）
fn fe_cswap(a: *Fe, b: *Fe, swap: u64) void {
    const mask = 0 -% swap;
    for i in [0..5) {
        const t = mask & (a[i] ^ b[i]);
        a[i] ^= t;
        b[i] ^= t;
    }
}

fn fe_select(a: Fe, b: Fe, pick_b: u64) Fe {
    const mask = 0 -% pick_b;
    var r: Fe = undefined;
    for i in [0..5) { r[i] = (a[i] & ~mask) | (b[i] & mask); }
    return r;
}

const fe_one = Fe{ 1, 0, 0, 0, 0 };
const fe_zero = Fe{ 0, 0, 0, 0, 0 };
// d = -121665 / 121666、2d、√-1（同 Go 的 edwards25519；测试里验它们）
const ed_d = Fe{ 929955233495203, 466365720129213, 1662059464998953, 2033849074728123, 1442794654840575 };
const ed_d2 = Fe{ 1859910466990425, 932731440258426, 1072319116312658, 1815898335770999, 633789495995903 };
const sqrt_m1 = Fe{ 1718705420411056, 234908883556509, 2233514472574048, 2117202627021982, 765476049583133 };

pub const IdentityError = error{identity_element};

pub const X25519 = struct {
    pub const key_len: usize = 32;

    // RFC 7748 第 5 节：Montgomery 阶梯，标量按规矩截好（低 3 位清 0、最高位清 0、次高位置 1）
    pub fn scalarmult(scalar: [32]u8, point: [32]u8) [32]u8 {
        var k = scalar;
        k[0] &= 248;
        k[31] &= 127;
        k[31] |= 64;
        var u = point;
        u[31] &= 127;
        const x1 = fe_from_bytes(&u);
        var x2 = fe_one;
        var z2 = fe_zero;
        var x3 = x1;
        var z3 = fe_one;
        var swap: u64 = 0;
        var t: i32 = 254;
        while (t >= 0) : (t -= 1) {
            const kt = ((k[(t >> 3) as usize] >> ((t & 7) as u3)) & 1) as u64;
            swap ^= kt;
            fe_cswap(&x2, &x3, swap);
            fe_cswap(&z2, &z3, swap);
            swap = kt;
            const a = fe_add(x2, z2);
            const aa = fe_sq(a);
            const b = fe_sub(x2, z2);
            const bb = fe_sq(b);
            const e = fe_sub(aa, bb);
            const c = fe_add(x3, z3);
            const d = fe_sub(x3, z3);
            const da = fe_mul(d, a);
            const cb = fe_mul(c, b);
            x3 = fe_sq(fe_add(da, cb));
            z3 = fe_mul(x1, fe_sq(fe_sub(da, cb)));
            x2 = fe_mul(aa, bb);
            z2 = fe_mul(e, fe_add(aa, fe_mul_small(e, 121665)));
        }
        fe_cswap(&x2, &x3, swap);
        fe_cswap(&z2, &z3, swap);
        return fe_to_bytes(fe_mul(x2, fe_invert(z2)));
    }

    pub fn public_key(secret: [32]u8) [32]u8 {
        var base = #zero([32]u8);
        base[0] = 9;
        return scalarmult(secret, base);
    }

    // 共享的秘密；对方给的点在小的子群里（结果全 0）报错
    pub fn shared(secret: [32]u8, their_public: [32]u8) IdentityError![32]u8 {
        const s = scalarmult(secret, their_public);
        var acc: u8 = 0;
        for b in s { acc |= b; }
        if (acc == 0) return error.identity_element;
        return s;
    }
};

// ---------------------------------------------------------------- Edwards 曲线的点

const Point = struct {
    x: Fe,
    y: Fe,
    z: Fe,
    t: Fe,
};

const identity = Point{ .x = fe_zero, .y = fe_one, .z = fe_one, .t = fe_zero };

fn pt_add(p: Point, q: Point) Point {
    const a = fe_mul(fe_sub(p.y, p.x), fe_sub(q.y, q.x));
    const b = fe_mul(fe_add(p.y, p.x), fe_add(q.y, q.x));
    const c = fe_mul(fe_mul(p.t, ed_d2), q.t);
    const d = fe_mul_small(fe_mul(p.z, q.z), 2);
    const e = fe_sub(b, a);
    const f = fe_sub(d, c);
    const g = fe_add(d, c);
    const h = fe_add(b, a);
    return .{ .x = fe_mul(e, f), .y = fe_mul(g, h), .t = fe_mul(e, h), .z = fe_mul(f, g) };
}

fn pt_double(p: Point) Point {
    const a = fe_sq(p.x);
    const b = fe_sq(p.y);
    const c = fe_mul_small(fe_sq(p.z), 2);
    const h = fe_add(a, b);
    const e = fe_sub(h, fe_sq(fe_add(p.x, p.y)));
    const g = fe_sub(a, b);
    const f = fe_add(c, g);
    return .{ .x = fe_mul(e, f), .y = fe_mul(g, h), .t = fe_mul(e, h), .z = fe_mul(f, g) };
}

fn pt_neg(p: Point) Point {
    return .{ .x = fe_neg(p.x), .y = p.y, .z = p.z, .t = fe_neg(p.t) };
}

fn pt_select(a: Point, b: Point, pick_b: u64) Point {
    return .{ .x = fe_select(a.x, b.x, pick_b), .y = fe_select(a.y, b.y, pick_b), .z = fe_select(a.z, b.z, pick_b), .t = fe_select(a.t, b.t, pick_b) };
}

// [k]p，k 是 32 字节小端（常数时间：每一位都加，再按位挑）
fn pt_mul(p: Point, k: *const [32]u8) Point {
    var r = identity;
    var i: i32 = 255;
    while (i >= 0) : (i -= 1) {
        r = pt_double(r);
        const bit = ((k[(i >> 3) as usize] >> ((i & 7) as u3)) & 1) as u64;
        r = pt_select(r, pt_add(r, p), bit);
    }
    return r;
}

fn pt_encode(p: Point) [32]u8 {
    const zi = fe_invert(p.z);
    const x = fe_mul(p.x, zi);
    const y = fe_mul(p.y, zi);
    var out = fe_to_bytes(y);
    out[31] |= #trunc(u8, fe_is_negative(x) << 7);
    return out;
}

// RFC 8032 第 5.1.3 节；不在曲线上、y 不规范的是 null
fn pt_decode(b: *const [32]u8) ?Point {
    var yb = b.*;
    const sign = (yb[31] >> 7) as u64;
    yb[31] &= 127;
    const y = fe_from_bytes(&yb);
    const canon = fe_to_bytes(y);
    for i in [0..32) {
        if (canon[i] != yb[i]) return null;
    }
    const yy = fe_sq(y);
    const u = fe_sub(yy, fe_one);
    const v = fe_add(fe_mul(ed_d, yy), fe_one);
    const v3 = fe_mul(fe_sq(v), v);
    var x = fe_mul(fe_mul(u, v3), fe_pow22523(fe_mul(u, fe_mul(fe_sq(v3), v))));
    const vxx = fe_mul(v, fe_sq(x));
    if (!fe_eq(vxx, u)) {
        if (!fe_eq(vxx, fe_neg(u))) return null;
        x = fe_mul(x, sqrt_m1);
    }
    if (fe_eq(x, fe_zero) and sign == 1) return null;
    if (fe_is_negative(x) != sign) x = fe_neg(x);
    return .{ .x, .y, .z = fe_one, .t = fe_mul(x, y) };
}

fn base_point() Point {
    var b = #zero([32]u8);
    b[0] = 0x58;
    for i in [1..32) { b[i] = 0x66; }
    return pt_decode(&b).?;
}

// ---------------------------------------------------------------- 标量（模 L = 2^252 + 27742317777372353535851937790883648493）

const ell = [4]u64{ 0x5812631a5cf5d3ed, 0x14def9dea2f79cd6, 0, 0x1000000000000000 };

// 64 字节（小端）模 L：lo + hi·2^256，hi·2^256 = mul(hi, R²)
fn reduce64(h: *const [64]u8, rr: []u64) [4]u64 {
    var m = Modulus.init(&ell, rr);
    var lo: [4]u64 = undefined;
    var hi: [4]u64 = undefined;
    limbs_le(&lo, h[0..32]);
    limbs_le(&hi, h[32..64]);
    var a: [4]u64 = undefined;
    var b: [4]u64 = undefined;
    m.mul(&a, &hi, rr);
    m.reduce(&b, &lo);
    m.add(&a, &a, &b);
    return a;
}

pub const SignatureError = error{ signature_verification_failed, bad_encoding };

pub const Ed25519 = struct {
    pub const seed_len: usize = 32;
    pub const public_len: usize = 32;
    pub const signature_len: usize = 64;

    pub const KeyPair = struct {
        seed: [32]u8,
        public_key: [32]u8,
        scalar: [32]u8, // 截好的 a
        prefix: [32]u8,

        pub fn from_seed(seed: [32]u8) KeyPair {
            const h = Sha512.hash(&seed);
            var a: [32]u8 = undefined;
            var prefix: [32]u8 = undefined;
            for i in [0..32) {
                a[i] = h[i];
                prefix[i] = h[32 + i];
            }
            a[0] &= 248;
            a[31] &= 127;
            a[31] |= 64;
            return .{ .seed, .public_key = pt_encode(pt_mul(base_point(), &a)), .scalar = a, .prefix };
        }

        // RFC 8032 第 5.1.6 节（确定性的：同一个消息同一个签名）
        pub fn sign(self: *const KeyPair, msg: []const u8) [64]u8 {
            var rr = #zero([4]u64);
            var h = Sha512.init();
            h.update(&self.prefix);
            h.update(msg);
            const rh = h.final();
            const r = reduce64(&rh, &rr);
            var rb: [32]u8 = undefined;
            bytes_le(&rb, &r);
            const big_r = pt_encode(pt_mul(base_point(), &rb));
            var h2 = Sha512.init();
            h2.update(&big_r);
            h2.update(&self.public_key);
            h2.update(msg);
            const kh = h2.final();
            const k = reduce64(&kh, &rr);
            var m = Modulus.init(&ell, &rr);
            var a: [4]u64 = undefined;
            limbs_le(&a, &self.scalar);
            m.reduce(&a, &a);
            var s: [4]u64 = undefined;
            m.mod_mul(&s, &k, &a);
            m.add(&s, &s, &r);
            var sig: [64]u8 = undefined;
            for i in [0..32) { sig[i] = big_r[i]; }
            bytes_le(sig[32..64], &s);
            return sig;
        }
    };

    // [S]B == R + [k]A；S 要小于 L，A、R 要解得开
    pub fn verify(sig: [64]u8, msg: []const u8, public_key: [32]u8) SignatureError!void {
        var s: [4]u64 = undefined;
        limbs_le(&s, sig[32..64]);
        if (!less(&s, &ell)) return error.bad_encoding;
        const a = pt_decode(&public_key) orelse return error.bad_encoding;
        var rbytes: [32]u8 = undefined;
        for i in [0..32) { rbytes[i] = sig[i]; }
        _ = pt_decode(&rbytes) orelse return error.bad_encoding;
        var h = Sha512.init();
        h.update(&rbytes);
        h.update(&public_key);
        h.update(msg);
        const kh = h.final();
        var rr = #zero([4]u64);
        const k = reduce64(&kh, &rr);
        var kb: [32]u8 = undefined;
        bytes_le(&kb, &k);
        var sb: [32]u8 = undefined;
        for i in [0..32) { sb[i] = sig[32 + i]; }
        const check = pt_add(pt_mul(base_point(), &sb), pt_neg(pt_mul(a, &kb)));
        const enc = pt_encode(check);
        var d: u8 = 0;
        for i in [0..32) { d |= enc[i] ^ rbytes[i]; }
        if (d != 0) return error.signature_verification_failed;
    }
};

// ---------------------------------------------------------------- 测试

import .kdf.{unhex};

fn h32(s: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = unhex(&out, s);
    return out;
}

test "Curve25519：常数（d、2d、√-1）对；X25519（RFC 7748 的 Alice 和 Bob）；Ed25519（RFC 8032 的第一个例子、长一点的消息），改了的签名验不过" {
    // d·121666 = -121665、2d = d + d、√-1 的平方是 -1
    #expect(fe_eq(fe_mul_small(ed_d, 121666), fe_neg(fe_mul_small(fe_one, 121665)))) catch |err| return err;
    #expect(fe_eq(ed_d2, fe_add(ed_d, ed_d))) catch |err| return err;
    #expect(fe_eq(fe_sq(sqrt_m1), fe_neg(fe_one))) catch |err| return err;
    var b: [64]u8 = undefined;
    const alice = h32("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a");
    const bob = h32("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb");
    const apub = X25519.public_key(alice);
    const bpub = X25519.public_key(bob);
    #expect(apub[0..] == unhex(&b, "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")) catch |err| return err;
    #expect(bpub[0..] == unhex(&b, "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")) catch |err| return err;
    const s1 = X25519.shared(alice, bpub) catch |err| return err;
    const s2 = X25519.shared(bob, apub) catch |err| return err;
    #expect(s1[0..] == unhex(&b, "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742") and s1[0..] == s2[0..]) catch |err| return err;
    #expect(if (X25519.shared(alice, #zero([32]u8))) |_| false else |_| true) catch |err| return err; // 小子群里的点
    const kp = Ed25519.KeyPair.from_seed(h32("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"));
    #expect(kp.public_key[0..] == unhex(&b, "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")) catch |err| return err;
    var sig = kp.sign("");
    #expect(sig[0..] == unhex(&b, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")) catch |err| return err;
    Ed25519.verify(sig, "", kp.public_key) catch |err| return err;
    var seed2: [32]u8 = undefined;
    for i in [0..32) { seed2[i] = i as u8; }
    const kp2 = Ed25519.KeyPair.from_seed(seed2);
    const msg = "basalt std.crypto ed25519 test messagebasalt std.crypto ed25519 test messagebasalt std.crypto ed25519 test message";
    const sig2 = kp2.sign(msg);
    #expect(kp2.public_key[0..] == unhex(&b, "03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8")) catch |err| return err;
    #expect(sig2[0..] == unhex(&b, "8291f77b86d61fedc694cdd209ffb87b905c94d8f72dbdc80dd8e8870e721ecb32f9ef9c5932eaa323663b63e619c710e7b4a61078f759f9093426b250de6705")) catch |err| return err;
    Ed25519.verify(sig2, msg, kp2.public_key) catch |err| return err;
    #expect(if (Ed25519.verify(sig2, "basalt", kp2.public_key)) |_| false else |_| true) catch |err| return err;
    sig[40] ^= 1;
    #expect(if (Ed25519.verify(sig, "", kp.public_key)) |_| false else |_| true) catch |err| return err;
}
