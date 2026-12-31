//*
JWT（RFC 7519；签名照 RFC 7515 的紧凑写法）：登录以后发给客户端的一串，服务器不用存也认得；调 GitHub、Google、苹果的接口也要它。

    const Login = struct { sub: []const u8, exp: i64, role: []const u8 = "" };
    const token = try jwt.sign(a, .{ .secret = key }, Login{ .sub = "42", .exp = time.unix() + 2 * 3600 });
    const who = try jwt.verify(Login, a, token, .{ .secret = key });   // 过期 error.expired，签名不对 error.bad_signature

    const mine = try crypto.PrivateKey.from_pem(pem);                   // 用私钥签：RS256、ES256、ES384、EdDSA 看是哪种钥匙
    const token = try jwt.sign(a, .{ .key = &mine }, claims, .{ .kid = "2026-1" });
    const their = try crypto.PublicKey.from_pem(public_pem);
    const who = try jwt.verify(Login, a, token, .{ .key = &their }, .{ .issuer = "https://accounts.example.com", .audience = "my-app" });

用哪种算法看给的是什么钥匙，不听令牌自己说的（“alg: none”、拿公钥当 HMAC 的密钥这两种老漏洞进不来）。
exp、nbf 有就查（写了 exp 的结构体里令牌没有它，读不成）；里面的字谁都看得见，别放秘密。没有加密的（JWE）。
*//
import std.core.base64;
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.time;
import .hash.sha2.{Sha256, Sha384, Sha512};
import .kdf.{Hmac, timing_safe_eql};
import .pk.curve25519.{Ed25519};
import .pk.ecc.{P256, P384};
import .pk.key.{PrivateKey, PublicKey};
import .pk.rsa.{sign_pkcs1v15, sign_pss, verify_pkcs1v15, verify_pss};

/// 拿什么签
pub const SignWith = union(enum) {
    secret: []const u8, // HMAC：签的和验的用同一个。至少 32 个随机字节（crypto.random_bytes），不是人想的口令
    key: *const PrivateKey
};

/// 拿什么验
pub const VerifyWith = union(enum) { secret: []const u8, key: *const PublicKey };

pub const Hash = enum { sha256, sha384, sha512 };

pub const SignOptions = struct {
    kid: []const u8 = "", // 是哪把钥匙：验的那边有好几把时照它挑
    hash: Hash = .sha256, // secret、RSA 用哪种散列：HS256 / HS384 / HS512、RS256……
    pss: bool = false, // RSA 用 PSS（PS256……）
};

pub const VerifyOptions = struct {
    now: ?i64 = null, // Unix 秒；不写是现在
    leeway: u32 = 0, // 两边的钟差几秒也算
    issuer: []const u8 = "", // 写了就要 iss 是它
    audience: []const u8 = "", // 写了就要 aud（一个或者一串）里有它
};

/// 令牌的头：挑钥匙时看
pub const Header = struct { alg: []const u8 = "", kid: []const u8 = "", typ: []const u8 = "" };

/// 把 claims（一个结构体）签成一串。常用的字段名：sub 是谁、exp 到什么时候（Unix 秒）、iat 什么时候发的、iss 谁发的、aud 给谁
pub fn sign(a: mem.Allocator, with: SignWith, claims: $T, o: SignOptions = .{}) ![]u8 {
    const name = alg_name(switch (with) { .secret => "HS", .key => |k| family(k, o.pss) }, o.hash);
    const head = if (o.kid.len == 0) fmt.alloc_print(a, $"{{\"alg\":\"{name}\",\"typ\":\"JWT\"}}")
        else try json.to_text(a, .{ .alg = name[0..], .typ = "JWT", .kid = o.kid });
    defer mem.free(a, head);
    const body = try json.to_text(a, claims, .{ .omit_null = true });
    defer mem.free(a, body);
    var sig: [1024]u8 = undefined;
    const front = url_len(head.len) + 1 + url_len(body.len);
    const out = mem.alloc(a, u8, front + 1 + url_len(sig.len));
    errdefer mem.free(a, out);
    _ = base64.encode_url(out, head);
    out[url_len(head.len)] = '.';
    _ = base64.encode_url(out[url_len(head.len) + 1 ..], body);
    const n = try seal(&sig, with, o, out[0..front]);
    out[front] = '.';
    const last = base64.encode_url(out[front + 1 ..], sig[0..n]);
    return mem.realloc(a, out, front + 1 + last.len);
}

/// 验签名、有没有过期，读成 T（字从 a 分配）。错误：bad_token（不是 JWT、读不成 T）、bad_signature（钥匙不对、改过）、
/// expired、not_yet（nbf 还没到）、wrong_issuer、wrong_audience
pub fn verify(T: type, a: mem.Allocator, token: []const u8, with: VerifyWith, o: VerifyOptions = .{}) !T {
    const p = Pieces.of(token) ?? return error.bad_token;
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    const head = json.parse(Header, t, try unwrap(t, p.head)) catch return error.bad_token;
    var sig: [1024]u8 = undefined;
    if (p.sig.len > 1360) return error.bad_signature;
    var room: [1400]u8 = undefined;
    const n = base64.decode_url(&room, p.sig) catch return error.bad_signature;
    if (n > sig.len) return error.bad_signature;
    try check(room[0..n], with, head.alg, p.signed);
    const body = try unwrap(t, p.body);
    const std_claims = json.parse(Known, t, body) catch return error.bad_token;
    const now = o.now ?? time.unix();
    if (std_claims.exp) |x| if (now as f64 >= x + o.leeway as f64) return error.expired;
    if (std_claims.nbf) |x| if ((now as f64) + o.leeway as f64 < x) return error.not_yet;
    if (o.issuer.len != 0 and std_claims.iss != o.issuer) return error.wrong_issuer;
    if (o.audience.len != 0 and !std_claims.for_me(o.audience)) return error.wrong_audience;
    return json.parse(T, a, body) catch |e| return if (e == error.out_of_memory) e else error.bad_token;
}

/// 不验，只看头：有好几把钥匙时照 kid 挑一把（字从 a 分配）
pub fn header(a: mem.Allocator, token: []const u8) !Header {
    const p = Pieces.of(token) ?? return error.bad_token;
    const s = try unwrap(a, p.head);
    defer mem.free(a, s);
    return json.parse(Header, a, s) catch return error.bad_token;
}

/// 不验，直接读里面写的：别人发给我们、只是拿来看的（自己当真的一律用 verify）
pub fn peek(T: type, a: mem.Allocator, token: []const u8) !T {
    const p = Pieces.of(token) ?? return error.bad_token;
    const s = try unwrap(a, p.body);
    defer mem.free(a, s);
    return json.parse(T, a, s) catch |e| return if (e == error.out_of_memory) e else error.bad_token;
}

// 规范里有名字的几个，类型不听 T 的
const Known = struct {
    exp: ?f64 = null, nbf: ?f64 = null, iss: []const u8 = "", aud: ?json.Value = null,

    fn for_me(self: *const Known, me: []const u8) bool {
        const v = self.aud ?? return false;
        if (v is .string s) return s == me;
        if (v is .array xs) for x in xs { if (x is .string s and s == me) return true; }
        return false;
    }
};

const Pieces = struct {
    head: []const u8, body: []const u8, sig: []const u8, signed: []const u8,

    fn of(token: []const u8) ?Pieces {
        const one = token.index_of_byte('.') ?? return null;
        const two = one + 1 + (token[one + 1 ..].index_of_byte('.') ?? return null);
        if (token[two + 1 ..].contains(".")) return null;
        return .{
            .head = token[0..one],
            .body = token[one + 1 .. two],
            .sig = token[two + 1 ..],
            .signed = token[0..two]
        };
    }
};

fn unwrap(a: mem.Allocator, s: []const u8) ![]u8 {
    const out = mem.alloc(a, u8, base64.max_decoded_len(s.len));
    errdefer mem.free(a, out);
    const n = base64.decode_url(out, s) catch return error.bad_token;
    return mem.realloc(a, out, n);
}

fn url_len(n: usize) usize { return (n * 4).div_ceil(3); } // 不补 =

fn family(k: *const PrivateKey, pss: bool) []const u8 {
    return switch (k.*) { .rsa => if (pss) "PS" else "RS", .p256 => "ES", .p384 => "ET", .ed25519 => "Ed" };
}

fn alg_name(kind: []const u8, h: Hash) []const u8 {
    if (kind == "ES") return "ES256";
    if (kind == "ET") return "ES384";
    if (kind == "Ed") return "EdDSA";
    const all = [_][]const u8{ "HS256", "HS384", "HS512", "RS256", "RS384", "RS512", "PS256", "PS384", "PS512" };
    return all[(if (kind == "HS") 0 else if (kind == "RS") 3 else 6) as usize + h as usize];
}

// 签 text，写进 out，返回多长
fn seal(out: *[1024]u8, with: SignWith, o: SignOptions, text: []const u8) !usize {
    switch (o.hash) {
        .sha256 => return seal_with(Sha256, out, with, o.pss, text),
        .sha384 => return seal_with(Sha384, out, with, o.pss, text),
        .sha512 => return seal_with(Sha512, out, with, o.pss, text),
    }
}

fn seal_with(H: type, out: *[1024]u8, with: SignWith, pss: bool, text: []const u8) !usize {
    switch (with) {
        .secret => |s| {
            if (s.len == 0) return error.bad_key;
            const m = Hmac(H).mac(s, text);
            mem.copy(out[0..], &m);
            return m.len;
        },
        .key => |k| switch (k.*) {
            .rsa => |*r| {
                const d = H.hash(text);
                return (try if (pss) sign_pss(H, out, &d, r) else sign_pkcs1v15(H, out, &d, r)).len;
            },
            .p256 => |*e| {
                const d = Sha256.hash(text);
                const s = e.sign(&d);
                mem.copy(out[0..], &s.r);
                mem.copy(out[32..], &s.s);
                return 64;
            },
            .p384 => |*e| {
                const d = Sha384.hash(text);
                const s = e.sign(&d);
                mem.copy(out[0..], &s.r);
                mem.copy(out[48..], &s.s);
                return 96;
            },
            .ed25519 => |*e| { const s = e.sign(text); mem.copy(out[0..], &s); return 64; },
        }
    }
}

// 头里说的算法要和手里的钥匙是一类
fn check(sig: []const u8, with: VerifyWith, alg: []const u8, text: []const u8) !void {
    if (alg.len != 5) return error.bad_signature;
    const size = alg[2..];
    if (size == "256" or alg == "EdDSA") return check_with(Sha256, sig, with, alg, text);
    if (size == "384") return check_with(Sha384, sig, with, alg, text);
    if (size == "512") return check_with(Sha512, sig, with, alg, text);
    return error.bad_signature;
}

fn check_with(H: type, sig: []const u8, with: VerifyWith, alg: []const u8, text: []const u8) !void {
    const kind = alg[0..2];
    switch (with) {
        .secret => |s| {
            if (kind != "HS" or s.len == 0 or !timing_safe_eql(&Hmac(H).mac(s, text), sig)) return error.bad_signature;
        },
        .key => |k| switch (k.*) {
            .rsa => |*r| {
                const d = H.hash(text);
                if (kind == "RS") verify_pkcs1v15(H, sig, &d, r) catch return error.bad_signature
                else if (kind == "PS") verify_pss(H, sig, &d, r) catch return error.bad_signature
                else return error.bad_signature;
            },
            .p256 => |*e| {
                if (alg != "ES256" or sig.len != 64) return error.bad_signature;
                P256.verify(
                    &Sha256.hash(text),
                    .{ .r = sig[0..32].*, .s = sig[32..64].* },
                    e.*
                ) catch return error.bad_signature;
            },
            .p384 => |*e| {
                if (alg != "ES384" or sig.len != 96) return error.bad_signature;
                P384.verify(
                    &Sha384.hash(text),
                    .{ .r = sig[0..48].*, .s = sig[48..96].* },
                    e.*
                ) catch return error.bad_signature;
            },
            .ed25519 => |*e| {
                if (alg != "EdDSA" or sig.len != 64) return error.bad_signature;
                Ed25519.verify(sig[0..64].*, text, e.*) catch return error.bad_signature;
            },
        }
    }
}

// ---------------------------------------------------------------- 测试（和 PyJWT 互相签、验过 64 个；这里钉住几样）

import std.core.testing;

test const Login = struct { sub: []const u8, exp: i64, role: ?[]const u8 = null };

test "签、验、过期、改过的、钥匙不对的、不是令牌的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const key = "0123456789abcdef0123456789abcdef";
    const token = try sign(a, .{ .secret = key }, Login{ .sub = "42", .exp = 1000 });
    try #expect(token.starts_with("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.") and (try peek(Login, a, token)).sub == "42");
    const who = try verify(Login, a, token, .{ .secret = key }, .{ .now = 999 });
    try #expect(who.sub == "42" and who.exp == 1000 and who.role == null);
    try #expect_error(error.expired, verify(Login, a, token, .{ .secret = key }, .{ .now = 1000 }));
    _ = try verify(Login, a, token, .{ .secret = key }, .{ .now = 1005, .leeway = 10 });
    try #expect_error(error.bad_signature, verify(Login, a, token, .{ .secret = "another" }, .{ .now = 1 }));
    try #expect_error(error.wrong_issuer, verify(Login, a, token, .{ .secret = key }, .{ .now = 1, .issuer = "me" }));
    const p = Pieces.of(token).!;
    const forged = [_][]const u8{ p.head, ".", "eyJzdWIiOiIxIiwiZXhwIjoxMDAwfQ", ".", p.sig }.concat(a);
    try #expect_error(error.bad_signature, verify(Login, a, forged, .{ .secret = key }, .{ .now = 1 }));
    // {"alg":"none"}，没有签名
    const none = [_][]const u8{ "eyJhbGciOiJub25lIn0.", p.body, "." }.concat(a);
    try #expect_error(error.bad_signature, verify(Login, a, none, .{ .secret = key }, .{ .now = 1 }));
    for bad in [_][]const u8{ "", "a.b", "a.b.c", "a.b.c.d", "!.!.!" } {
        try #expect_error(error.bad_token, verify(Login, a, bad, .{ .secret = key }, .{ .now = 1 }));
    }
}

test "RFC 7515 附录 A.1、A.3 的例子" {
    const a = testing.allocator();
    const C = struct { iss: []const u8 };
    const at = VerifyOptions{ .now = 1300819379 };
    var secret: [70]u8 = undefined;
    const n = try base64.decode_url(
        &secret, "AyM1SysPpbyDfgZld3umj1qzKObwVMkoqQ-EstJQLr_T-1qS0gZH75aKtMN3Yj0iPS4hcgUuTwjAzZr1Z9CAow"
    );
    const hs = try verify(C, a,
        "eyJ0eXAiOiJKV1QiLA0KICJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ.dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        .{ .secret = secret[0..n] }, at);
    defer mem.free(a, hs.iss);
    try #expect(hs.iss == "joe");
    var sec1: [65]u8 = undefined;
    sec1[0] = 4;
    _ = try base64.decode_url(sec1[1..], "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU");
    _ = try base64.decode_url(sec1[33..], "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0");
    const key = PublicKey{ .p256 = try P256.PublicKey.from_sec1(&sec1) };
    const es_token = "eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ.DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSApmWQxfKTUJqPP3-Kg6NU1Q";
    const es = try verify(C, a, es_token, .{ .key = &key }, at);
    defer mem.free(a, es.iss);
    try #expect(es.iss == "joe");
    try #expect_error(error.bad_signature, verify(C, a, es_token, .{ .secret = &sec1 }, at)); // 拿公钥当密钥的那种
}
