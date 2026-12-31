// 私钥、公钥文件（PEM）：是哪种算法看文件自己写的。TLS 的服务器、JWT 都用它
import std.core.base64;
import .curve25519.{Ed25519};
import .ecc.{P256, P384};
import .rsa.{Der, RsaPrivateKey, RsaPublicKey};

const oid_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";
const oid_ec = "\x2a\x86\x48\xce\x3d\x02\x01";
const oid_p256 = "\x2a\x86\x48\xce\x3d\x03\x01\x07";
const oid_p384 = "\x2b\x81\x04\x00\x22";
const oid_ed25519 = "\x2b\x65\x70";

/// 私钥（ECDSA P-256 / P-384、Ed25519、RSA）
pub const PrivateKey = union(enum) {
    p256: P256.KeyPair,
    p384: P384.KeyPair,
    ed25519: Ed25519.KeyPair,
    rsa: RsaPrivateKey,

    /// PEM：PKCS#8 的 "PRIVATE KEY"（EC、Ed25519、RSA）、SEC 1 的 "EC PRIVATE KEY"、PKCS#1 的 "RSA PRIVATE KEY"。加了口令的不认
    pub fn from_pem(pem: []const u8) !PrivateKey {
        var room: [4096]u8 = undefined;
        const x = try open_pem(pem, &room);
        if (x.label == "EC PRIVATE KEY") return ec_private_key(x.der, null) catch return error.bad_key;
        if (x.label == "RSA PRIVATE KEY") return .{ .rsa = RsaPrivateKey.from_der(x.der) catch return error.bad_key };
        if (x.label != "PRIVATE KEY") return error.bad_key;
        return pkcs8(x.der) catch return error.bad_key;
    }

    /// 对应的公钥
    pub fn public(self: *const PrivateKey) PublicKey {
        return switch (self.*) {
            .p256 => |*k| .{ .p256 = k.public_key },
            .p384 => |*k| .{ .p384 = k.public_key },
            .ed25519 => |*k| .{ .ed25519 = k.public_key },
            .rsa => |*k| .{ .rsa = k.pk },
        };
    }
};

/// 公钥，种类同 PrivateKey
pub const PublicKey = union(enum) {
    p256: P256.PublicKey,
    p384: P384.PublicKey,
    ed25519: [32]u8,
    rsa: RsaPublicKey,

    /// PEM：SPKI 的 "PUBLIC KEY"、PKCS#1 的 "RSA PUBLIC KEY"
    pub fn from_pem(pem: []const u8) !PublicKey {
        var room: [4096]u8 = undefined;
        const x = try open_pem(pem, &room);
        if (x.label == "RSA PUBLIC KEY")
            return .{ .rsa = RsaPublicKey.from_pkcs1_der(x.der) catch return error.bad_key };
        if (x.label != "PUBLIC KEY") return error.bad_key;
        return spki(x.der) catch return error.bad_key;
    }
};

const Opened = struct { label: []const u8, der: []const u8 };

fn open_pem(pem: []const u8, room: []u8) !Opened {
    const after = pem.split_once("-----BEGIN ") ?? return error.bad_key;
    const .{ .head = label, .tail = rest } = after.tail.split_once("-----") ?? return error.bad_key;
    const body = (rest.split_once("-----END") ?? return error.bad_key).head;
    if (base64.max_decoded_len(body.len) > room.len) return error.bad_key;
    return .{ .label, .der = room[0 .. base64.decode(room, body) catch return error.bad_key] };
}

fn pkcs8(der: []const u8) !PrivateKey {
    var d = Der{ .s = der };
    var seq = Der{ .s = try d.take(0x30) };
    _ = try seq.take(0x02); // 版本
    var alg = Der{ .s = try seq.take(0x30) };
    const oid = try alg.take(0x06);
    const inner = try seq.take(0x04);
    if (oid == oid_ed25519) { // CurvePrivateKey ::= OCTET STRING（32 字节的种子）
        var id = Der{ .s = inner };
        const seed = try id.take(0x04);
        if (seed.len != 32) return error.bad_key;
        return .{ .ed25519 = Ed25519.KeyPair.from_seed(seed[0..32].*) };
    }
    if (oid == oid_rsa) return .{ .rsa = try RsaPrivateKey.from_der(der) };
    if (oid != oid_ec) return error.bad_key;
    return ec_private_key(inner, try alg.take(0x06));
}

// SEC 1 的 ECPrivateKey：SEQUENCE { 1, OCTET STRING d, [0] 曲线（PKCS#8 里在外面）, [1] 公钥 }
fn ec_private_key(der: []const u8, outside: ?[]const u8) !PrivateKey {
    var d = Der{ .s = der };
    var seq = Der{ .s = try d.take(0x30) };
    _ = try seq.take(0x02);
    const secret = try seq.take(0x04);
    var curve = outside;
    if (seq.s.len != 0 and seq.s[0] == 0xa0) {
        var named = Der{ .s = try seq.take(0xa0) };
        curve = try named.take(0x06);
    }
    const oid = curve ?? return error.bad_key;
    if (oid == oid_p256 and secret.len == 32) return .{ .p256 = try P256.KeyPair.from_secret(secret[0..32].*) };
    if (oid == oid_p384 and secret.len == 48) return .{ .p384 = try P384.KeyPair.from_secret(secret[0..48].*) };
    return error.bad_key;
}

// SubjectPublicKeyInfo：SEQUENCE { SEQUENCE { 算法, 曲线 }, BIT STRING { 公钥 } }
fn spki(der: []const u8) !PublicKey {
    var d = Der{ .s = der };
    var seq = Der{ .s = try d.take(0x30) };
    var alg = Der{ .s = try seq.take(0x30) };
    const oid = try alg.take(0x06);
    const bits = try seq.take(0x03);
    if (bits.len < 2 or bits[0] != 0) return error.bad_key;
    const key = bits[1..];
    if (oid == oid_rsa) return .{ .rsa = try RsaPublicKey.from_pkcs1_der(key) };
    if (oid == oid_ed25519) return if (key.len == 32) .{ .ed25519 = key[0..32].* } else error.bad_key;
    if (oid != oid_ec) return error.bad_key;
    const curve = try alg.take(0x06);
    if (curve == oid_p256) return .{ .p256 = try P256.PublicKey.from_sec1(key) };
    if (curve == oid_p384) return .{ .p384 = try P384.PublicKey.from_sec1(key) };
    return error.bad_key;
}
