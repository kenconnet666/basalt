//*
X.509 证书（RFC 5280）：DER 的解析、签名的验证（RSA PKCS#1 v1.5 / PSS、ECDSA P-256 / P-384、Ed25519）、证书链（到信任的根）、
主机名（只看 subjectAltName 的 DNS 名字和 IP，不退回到 CN——同 Go 1.15 起、浏览器的做法）。解析不分配：字段都是指在证书字节里的切片。

    const cert = try x509.Certificate.parse(der);
    try x509.verify_chain(chain, &roots, "example.com", now);
*//

import std.io;
import std.core.mem;
import std.crypto;

pub const Error = error{
    bad_certificate, // DER 写错了、缺字段
    unsupported_certificate, // 不认的公钥 / 签名算法、关键的扩展不认
    bad_signature,
    certificate_expired, // 不在有效期里
    unknown_issuer, // 找不到签它的、也不是信任的根签的
    not_a_ca, // 中间证书没说自己是 CA、不能签证书
    path_too_long,
    hostname_mismatch,
};

// ---------------------------------------------------------------- DER

// 一个 DER 元素：标签和内容
pub const Element = struct {
    tag: u8,
    body: []const u8,
    whole: []const u8, // 连标签和长度
};

pub const Der = struct {
    s: []const u8,

    pub fn done(self: *const Der) bool {
        return self.s.len == 0;
    }

    pub fn peek_tag(self: *const Der) ?u8 {
        return if (self.s.len > 0) self.s[0] else null;
    }

    // 下一个元素（定长的；长度要最短的写法）
    pub fn next(self: *Der) Error!Element {
        const s = self.s;
        if (s.len < 2) return error.bad_certificate;
        const tag = s[0];
        if (tag & 0x1f == 0x1f) return error.bad_certificate; // 多字节的标签不用
        var len: usize = s[1];
        var at: usize = 2;
        if (len & 0x80 != 0) {
            const n = len & 0x7f;
            if (n == 0 or n > 4 or s.len < 2 + n or s[2] == 0) return error.bad_certificate;
            len = 0;
            for i in [0..n) { len = len << 8 | s[2 + i]; }
            if (len < 0x80) return error.bad_certificate;
            at = 2 + n;
        }
        if (s.len - at < len) return error.bad_certificate;
        self.s = s[at + len ..];
        return .{ .tag, .body = s[at .. at + len], .whole = s[0 .. at + len] };
    }

    // 下一个元素，标签要是 tag
    pub fn expect(self: *Der, tag: u8) Error![]const u8 {
        const e = self.next() catch |err| return err;
        if (e.tag != tag) return error.bad_certificate;
        return e.body;
    }

    // 下一个元素标签是 tag 就拿走，不是就不动
    pub fn optional(self: *Der, tag: u8) Error!?[]const u8 {
        if (self.s.len == 0 or self.s[0] != tag) return null;
        return self.expect(tag) catch |err| return err;
    }
};

// ---------------------------------------------------------------- 算法

pub const KeyAlgo = enum { rsa, ec_p256, ec_p384, ed25519, other };

pub const SigAlgo = enum {
    rsa_pkcs1_sha256, rsa_pkcs1_sha384, rsa_pkcs1_sha512,
    rsa_pss_sha256, rsa_pss_sha384, rsa_pss_sha512,
    ecdsa_sha256, ecdsa_sha384, ecdsa_sha512,
    ed25519, other,
};

const oid_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";
const oid_rsa_pss = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0a";
const oid_rsa_sha256 = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0b";
const oid_rsa_sha384 = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0c";
const oid_rsa_sha512 = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0d";
const oid_ec = "\x2a\x86\x48\xce\x3d\x02\x01";
const oid_p256 = "\x2a\x86\x48\xce\x3d\x03\x01\x07";
const oid_p384 = "\x2b\x81\x04\x00\x22";
const oid_ecdsa_sha256 = "\x2a\x86\x48\xce\x3d\x04\x03\x02";
const oid_ecdsa_sha384 = "\x2a\x86\x48\xce\x3d\x04\x03\x03";
const oid_ecdsa_sha512 = "\x2a\x86\x48\xce\x3d\x04\x03\x04";
const oid_ed25519 = "\x2b\x65\x70";
const oid_sha256 = "\x60\x86\x48\x01\x65\x03\x04\x02\x01";
const oid_sha384 = "\x60\x86\x48\x01\x65\x03\x04\x02\x02";
const oid_sha512 = "\x60\x86\x48\x01\x65\x03\x04\x02\x03";
const oid_san = "\x55\x1d\x11";
const oid_basic_constraints = "\x55\x1d\x13";
const oid_key_usage = "\x55\x1d\x0f";
const oid_ext_key_usage = "\x55\x1d\x25";
const oid_name_constraints = "\x55\x1d\x1e";
const oid_cert_policies = "\x55\x1d\x20";
const oid_policy_constraints = "\x55\x1d\x24";
const oid_inhibit_any = "\x55\x1d\x36";
const oid_common_name = "\x55\x04\x03";

// AlgorithmIdentifier 里的签名算法（RSA-PSS 的参数要是“同一个哈希、MGF1 同一个哈希、盐长等于哈希长”，TLS / 证书里都是这样）
fn sig_algo(alg: []const u8) Error!SigAlgo {
    var d = Der{ .s = alg };
    const oid = d.expect(0x06) catch |err| return err;
    if (oid == oid_rsa_sha256) return .rsa_pkcs1_sha256;
    if (oid == oid_rsa_sha384) return .rsa_pkcs1_sha384;
    if (oid == oid_rsa_sha512) return .rsa_pkcs1_sha512;
    if (oid == oid_ecdsa_sha256) return .ecdsa_sha256;
    if (oid == oid_ecdsa_sha384) return .ecdsa_sha384;
    if (oid == oid_ecdsa_sha512) return .ecdsa_sha512;
    if (oid == oid_ed25519) return .ed25519;
    if (oid == oid_rsa_pss) {
        // RSASSA-PSS-params ::= SEQUENCE { [0] hashAlgorithm, [1] maskGenAlgorithm, [2] saltLength, … }：只看哈希
        var params = Der{ .s = d.expect(0x30) catch |err| return err };
        const h0 = (params.optional(0xa0) catch |err| return err) orelse return error.unsupported_certificate;
        var hd = Der{ .s = h0 };
        var hseq = Der{ .s = hd.expect(0x30) catch |err| return err };
        const hoid = hseq.expect(0x06) catch |err| return err;
        if (hoid == oid_sha256) return .rsa_pss_sha256;
        if (hoid == oid_sha384) return .rsa_pss_sha384;
        if (hoid == oid_sha512) return .rsa_pss_sha512;
        return error.unsupported_certificate;
    }
    return .other;
}

// ---------------------------------------------------------------- 证书

pub const Certificate = struct {
    der: []const u8,
    tbs: []const u8, // 签名签的是这一段（连标签）
    version: u8,
    issuer: []const u8, // Name 的整个 DER：比签发人就是逐字节比
    subject: []const u8,
    not_before: i64, // Unix 秒
    not_after: i64,
    key_algo: KeyAlgo,
    public_key: []const u8, // RSA：PKCS#1 的 RSAPublicKey；EC：SEC 1 的点；Ed25519：32 个字节
    sig_algo: SigAlgo,
    signature: []const u8,
    is_ca: bool = false,
    path_len: ?u32 = null,
    key_usage: ?u16 = null, // 有 keyUsage 扩展时的位（bit 5 = keyCertSign，bit 0 = digitalSignature）
    san: ?[]const u8 = null, // subjectAltName 的 GeneralNames 的内容

    pub fn parse(der: []const u8) Error!Certificate {
        var outer = Der{ .s = der };
        var cert_seq = Der{ .s = outer.expect(0x30) catch |err| return err };
        if (!outer.done()) return error.bad_certificate;
        const tbs_el = cert_seq.next() catch |err| return err;
        if (tbs_el.tag != 0x30) return error.bad_certificate;
        const outer_alg = cert_seq.expect(0x30) catch |err| return err;
        const sig_bits = cert_seq.expect(0x03) catch |err| return err;
        if (sig_bits.len == 0 or sig_bits[0] != 0) return error.bad_certificate; // 签名的 BIT STRING 没有空着的位
        var c = Certificate{
            .der, .tbs = tbs_el.whole, .version = 1, .issuer = "", .subject = "", .not_before = 0, .not_after = 0,
            .key_algo = .other, .public_key = "", .sig_algo = sig_algo(outer_alg) catch |err| return err, .signature = sig_bits[1..],
        };
        var t = Der{ .s = tbs_el.body };
        if (t.optional(0xa0) catch |err| return err) |v| {
            var vd = Der{ .s = v };
            const ver = vd.expect(0x02) catch |err| return err;
            if (ver.len != 1 or ver[0] > 2) return error.bad_certificate;
            c.version = ver[0] + 1;
        }
        _ = t.expect(0x02) catch |err| return err; // 序列号
        const inner_alg = t.expect(0x30) catch |err| return err;
        if (!(inner_alg == outer_alg)) return error.bad_certificate; // 两处的签名算法要一样
        c.issuer = (t.next() catch |err| return err).whole;
        var validity = Der{ .s = t.expect(0x30) catch |err| return err };
        c.not_before = parse_time(validity.next() catch |err| return err) catch |err| return err;
        c.not_after = parse_time(validity.next() catch |err| return err) catch |err| return err;
        c.subject = (t.next() catch |err| return err).whole;
        var spki = Der{ .s = t.expect(0x30) catch |err| return err };
        var kalg = Der{ .s = spki.expect(0x30) catch |err| return err };
        const koid = kalg.expect(0x06) catch |err| return err;
        const key_bits = spki.expect(0x03) catch |err| return err;
        if (key_bits.len == 0 or key_bits[0] != 0) return error.bad_certificate;
        c.public_key = key_bits[1..];
        if (koid == oid_rsa) {
            c.key_algo = .rsa;
        } else if (koid == oid_ec) {
            const curve = kalg.expect(0x06) catch |err| return err;
            c.key_algo = if (curve == oid_p256) .ec_p256 else if (curve == oid_p384) .ec_p384 else .other;
        } else if (koid == oid_ed25519) {
            c.key_algo = .ed25519;
        }
        _ = t.optional(0xa1) catch |err| return err;
        _ = t.optional(0xa2) catch |err| return err;
        if (t.optional(0xa3) catch |err| return err) |ext_wrap| {
            var ew = Der{ .s = ext_wrap };
            var exts = Der{ .s = ew.expect(0x30) catch |err| return err };
            while (!exts.done()) {
                var ext = Der{ .s = exts.expect(0x30) catch |err| return err };
                const id = ext.expect(0x06) catch |err| return err;
                var critical = false;
                if (ext.optional(0x01) catch |err| return err) |b| critical = b.len == 1 and b[0] != 0;
                const value = ext.expect(0x04) catch |err| return err;
                c.extension(id, value, critical) catch |err| return err;
            }
        }
        return c;
    }

    fn extension(self: *Certificate, id: []const u8, value: []const u8, critical: bool) Error!void {
        var v = Der{ .s = value };
        if (id == oid_san) {
            self.san = v.expect(0x30) catch |err| return err;
        } else if (id == oid_basic_constraints) {
            var bc = Der{ .s = v.expect(0x30) catch |err| return err };
            if (bc.optional(0x01) catch |err| return err) |b| self.is_ca = b.len == 1 and b[0] != 0;
            if (bc.optional(0x02) catch |err| return err) |n| {
                if (n.len == 0 or n.len > 2 or n[0] & 0x80 != 0) return error.bad_certificate;
                var x: u32 = 0;
                for byte in n { x = x << 8 | byte; }
                self.path_len = x;
            }
        } else if (id == oid_key_usage) {
            const bits = v.expect(0x03) catch |err| return err;
            if (bits.len < 2) return error.bad_certificate;
            // BIT STRING 的第 0 位是第一个字节的最高位
            var u: u16 = 0;
            for i in [0..#min(bits.len - 1, 2)) {
                for b in [0..8) {
                    if ((bits[1 + i] >> ((7 - b) as u3)) & 1 == 1) u |= (1 as u16) << ((8 * i + b) as u4);
                }
            }
            self.key_usage = u;
        } else if (critical and !(id == oid_ext_key_usage or id == oid_cert_policies or id == oid_policy_constraints or id == oid_inhibit_any)) {
            // 不认的关键扩展（比如 nameConstraints）：不能当它不存在
            return error.unsupported_certificate;
        }
    }

    // self 是 issuer 签的（签发人的名字对得上、签名验得过）
    pub fn verify_signed_by(self: *const Certificate, issuer: *const Certificate) Error!void {
        if (!(self.issuer == issuer.subject)) return error.unknown_issuer;
        return verify_signature(self.sig_algo, self.tbs, self.signature, issuer.key_algo, issuer.public_key);
    }

    // 主机名对得上 subjectAltName 里的 DNS 名字（*.example.com 只配最左边的一段）或者 IP
    pub fn verify_hostname(self: *const Certificate, host: []const u8) Error!void {
        const san = self.san orelse return error.hostname_mismatch;
        var ip: [16]u8 = undefined;
        const ip_len = parse_ip(host, &ip);
        var names = Der{ .s = san };
        while (!names.done()) {
            const n = names.next() catch |err| return err;
            if (ip_len == 0 and n.tag == 0x82 and dns_match(n.body, host)) return;
            if (ip_len != 0 and n.tag == 0x87 and n.body == ip[0..ip_len]) return;
        }
        return error.hostname_mismatch;
    }
};

// UTCTime（YYMMDDHHMMSSZ，50 以前是 20xx）或者 GeneralizedTime（YYYYMMDDHHMMSSZ）→ Unix 秒
fn parse_time(e: Element) Error!i64 {
    const s = e.body;
    var year: i64 = 0;
    var rest: []const u8 = "";
    if (e.tag == 0x17 and s.len == 13) {
        year = digits(s[0..2]) catch |err| return err;
        year += if (year < 50) 2000 else 1900;
        rest = s[2..];
    } else if (e.tag == 0x18 and s.len == 15) {
        year = digits(s[0..4]) catch |err| return err;
        rest = s[4..];
    } else {
        return error.bad_certificate;
    }
    if (rest[10] != 'Z') return error.bad_certificate;
    const month = digits(rest[0..2]) catch |err| return err;
    const day = digits(rest[2..4]) catch |err| return err;
    const hour = digits(rest[4..6]) catch |err| return err;
    const minute = digits(rest[6..8]) catch |err| return err;
    const second = digits(rest[8..10]) catch |err| return err;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return error.bad_certificate;
    return days_from_civil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
}

fn digits(s: []const u8) Error!i64 {
    var v: i64 = 0;
    for c in s {
        if (c < '0' or c > '9') return error.bad_certificate;
        v = v * 10 + ((c - '0') as i64);
    }
    return v;
}

// 公历的年月日 → 1970-01-01 起的天数（Howard Hinnant 的 days_from_civil）
fn days_from_civil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = (if (y >= 0) y else y - 399) / 400;
    const yoe = y - era * 400;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = (153 * mp + 2) / 5 + d - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

// DNS 名字比较（不分大小写，结尾的点不算）；*. 开头的只配一段、不配顶级域（*.com）
fn dns_match(pattern_in: []const u8, host_in: []const u8) bool {
    const pattern = if (pattern_in.ends_with(".")) pattern_in[0..^1] else pattern_in;
    const host = if (host_in.ends_with(".")) host_in[0..^1] else host_in;
    if (pattern.len == 0 or host.len == 0) return false;
    if (pattern.starts_with("*.")) {
        const suffix = pattern[1..]; // .example.com
        if (suffix[1..].index_of_byte('.') == null) return false;
        const dot = host.index_of_byte('.') orelse return false;
        if (dot == 0) return false;
        return eql_ascii_nocase(host[dot..], suffix);
    }
    return eql_ascii_nocase(pattern, host);
}

fn eql_ascii_nocase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for i in [0..a.len) {
        const x = if (a[i] >= 'A' and a[i] <= 'Z') a[i] + 32 else a[i];
        const y = if (b[i] >= 'A' and b[i] <= 'Z') b[i] + 32 else b[i];
        if (x != y) return false;
    }
    return true;
}

// "1.2.3.4" → 4 个字节；"::1" 这样的 IPv6 → 16 个字节；不是 IP 是 0
fn parse_ip(s: []const u8, out: *[16]u8) usize {
    if (s.index_of_byte(':') != null) {
        var tmp: [64]u8 = undefined;
        if (s.len + 4 > tmp.len) return 0;
        tmp[0] = '[';
        for i in [0..s.len) { tmp[1 + i] = s[i]; }
        tmp[1 + s.len] = ']';
        tmp[2 + s.len] = ':';
        tmp[3 + s.len] = '1';
        const a = std_addr(tmp[0 .. s.len + 4]) orelse return 0;
        out.* = a.ip;
        return 16;
    }
    var parts: u32 = 0;
    var v: u32 = 0;
    var have = false;
    for c in s {
        if (c == '.') {
            if (!have or parts == 3) return 0;
            out[parts] = v as u8;
            parts += 1;
            v = 0;
            have = false;
        } else if (c >= '0' and c <= '9') {
            v = v * 10 + (c - '0');
            if (v > 255) return 0;
            have = true;
        } else {
            return 0;
        }
    }
    if (!have or parts != 3) return 0;
    out[3] = v as u8;
    return 4;
}

fn std_addr(s: []const u8) ?io.Address {
    return io.Address.parse(s);
}

// 签名算法用的哈希算出来放进 buf
fn hash_for(buf: *[64]u8, algo: SigAlgo, data: []const u8) []const u8 {
    switch (algo) {
        .rsa_pkcs1_sha384, .rsa_pss_sha384, .ecdsa_sha384 => {
            const h = crypto.Sha384.hash(data);
            mem.copy(buf[0..48], &h);
            return buf[0..48];
        },
        .rsa_pkcs1_sha512, .rsa_pss_sha512, .ecdsa_sha512 => {
            const h = crypto.Sha512.hash(data);
            mem.copy(buf[0..64], &h);
            return buf[0..64];
        },
        else => {
            const h = crypto.Sha256.hash(data);
            mem.copy(buf[0..32], &h);
            return buf[0..32];
        },
    }
}

// 用公钥验一段数据的签名（证书链、TLS 的 CertificateVerify 都用它）
pub fn verify_signature(algo: SigAlgo, data: []const u8, sig: []const u8, key_algo: KeyAlgo, key: []const u8) Error!void {
    var buf: [64]u8 = undefined;
    switch (algo) {
        .rsa_pkcs1_sha256, .rsa_pkcs1_sha384, .rsa_pkcs1_sha512, .rsa_pss_sha256, .rsa_pss_sha384, .rsa_pss_sha512 => {
            if (key_algo != .rsa) return error.bad_signature;
            const pk = crypto.RsaPublicKey.from_pkcs1_der(key) catch return error.unsupported_certificate;
            const d = hash_for(&buf, algo, data);
            const r = switch (algo) {
                .rsa_pkcs1_sha256 => crypto.verify_pkcs1v15(crypto.Sha256, sig, d, &pk),
                .rsa_pkcs1_sha384 => crypto.verify_pkcs1v15(crypto.Sha384, sig, d, &pk),
                .rsa_pkcs1_sha512 => crypto.verify_pkcs1v15(crypto.Sha512, sig, d, &pk),
                .rsa_pss_sha256 => crypto.verify_pss(crypto.Sha256, sig, d, &pk),
                .rsa_pss_sha384 => crypto.verify_pss(crypto.Sha384, sig, d, &pk),
                else => crypto.verify_pss(crypto.Sha512, sig, d, &pk),
            };
            r catch return error.bad_signature;
        },
        .ecdsa_sha256, .ecdsa_sha384, .ecdsa_sha512 => {
            const d = hash_for(&buf, algo, data);
            if (key_algo == .ec_p256) {
                const pk = crypto.P256.PublicKey.from_sec1(key) catch return error.bad_certificate;
                const s = crypto.P256.Signature.from_der(sig) catch return error.bad_signature;
                crypto.P256.verify(d, s, pk) catch return error.bad_signature;
            } else if (key_algo == .ec_p384) {
                const pk = crypto.P384.PublicKey.from_sec1(key) catch return error.bad_certificate;
                const s = crypto.P384.Signature.from_der(sig) catch return error.bad_signature;
                crypto.P384.verify(d, s, pk) catch return error.bad_signature;
            } else {
                return error.bad_signature;
            }
        },
        .ed25519 => {
            if (key_algo != .ed25519 or key.len != 32 or sig.len != 64) return error.bad_signature;
            var pk: [32]u8 = undefined;
            var sg: [64]u8 = undefined;
            mem.copy(&pk, key);
            mem.copy(&sg, sig);
            crypto.Ed25519.verify(sg, data, pk) catch return error.bad_signature;
        },
        .other => return error.unsupported_certificate,
    }
}

// 信任的根证书（解析好的；字节归建它的人管）
pub const Roots = struct {
    certs: []const Certificate,

    // 签 cert 的根（名字对得上、签名验得过）
    fn find_issuer(self: *const Roots, cert: *const Certificate) ?*const Certificate {
        for *r in self.certs {
            if (r.subject == cert.issuer) {
                if (cert.verify_signed_by(r)) |_| return r else |_| {}
            }
        }
        return null;
    }
};

// 服务器给的链（第一个是自己的证书，后面的中间证书顺序不限）验到信任的根，再查主机名；now 是 Unix 秒
pub fn verify_chain(chain: []const Certificate, roots: *const Roots, host: []const u8, now: i64) Error!void {
    if (chain.len == 0) return error.bad_certificate;
    chain[0].verify_hostname(host) catch |err| return err;
    var cur = &chain[0];
    var depth: u32 = 0;
    while (true) {
        if (now < cur.not_before or now > cur.not_after) return error.certificate_expired;
        if (roots.find_issuer(cur)) |root| {
            if (now < root.not_before or now > root.not_after) return error.certificate_expired;
            return;
        }
        // 从服务器给的里找签它的中间证书
        var issuer: ?*const Certificate = null;
        for *c in chain[1..] {
            if (c == cur or !(c.subject == cur.issuer)) continue;
            if (cur.verify_signed_by(c)) |_| {
                issuer = c;
                break;
            } else |_| {}
        }
        const next = issuer orelse return error.unknown_issuer;
        if (!next.is_ca) return error.not_a_ca;
        if (next.key_usage) |u| {
            if (u & (1 << 5) == 0) return error.not_a_ca; // keyCertSign
        }
        if (next.path_len) |limit| {
            if (depth > limit) return error.path_too_long;
        }
        depth += 1;
        if (depth > 10) return error.path_too_long;
        cur = next;
    }
}

// ---------------------------------------------------------------- 测试

// testdata：P-256 的根 → RSA-2048 的中间证书（路径长 0）→ P-256 的叶子（SHA-384 签，*.basalt.test、basalt.test、10.0.0.1），
// 2020-01-01 到 2099-01-01（cryptography 生成的）
const ca_der = #embed_file("testdata/ca.der");
const inter_der = #embed_file("testdata/intermediate.der");
const leaf_der = #embed_file("testdata/leaf.der");

test "X.509：解析、签名、证书链（中间证书顺序不限）、主机名（通配只配一段）、有效期、不信任的根" {
    const ca = Certificate.parse(ca_der) catch |err| return err;
    const inter = Certificate.parse(inter_der) catch |err| return err;
    const leaf = Certificate.parse(leaf_der) catch |err| return err;
    #expect(ca.is_ca and ca.key_algo == .ec_p256 and inter.key_algo == .rsa and inter.path_len.? == 0) catch |err| return err;
    #expect(leaf.sig_algo == .rsa_pkcs1_sha384 and !leaf.is_ca and leaf.not_before == 1577836800 and leaf.not_after == 4070908800) catch |err| return err;
    leaf.verify_signed_by(&inter) catch |err| return err;
    inter.verify_signed_by(&ca) catch |err| return err;
    #expect(if (leaf.verify_signed_by(&ca)) |_| false else |_| true) catch |err| return err;
    const root_list = [_]Certificate{ca};
    const roots = Roots{ .certs = &root_list };
    const now: i64 = 1800000000;
    const chain = [_]Certificate{ leaf, inter };
    verify_chain(&chain, &roots, "www.basalt.test", now) catch |err| return err;
    verify_chain(&chain, &roots, "BASALT.test.", now) catch |err| return err;
    verify_chain(&chain, &roots, "10.0.0.1", now) catch |err| return err;
    const reordered = [_]Certificate{ leaf, ca, inter }; // 多给的、顺序乱的
    verify_chain(&reordered, &roots, "a.basalt.test", now) catch |err| return err;
    #expect(if (verify_chain(&chain, &roots, "a.b.basalt.test", now)) |_| false else |e| e == error.hostname_mismatch) catch |err| return err;
    #expect(if (verify_chain(&chain, &roots, "10.0.0.2", now)) |_| false else |e| e == error.hostname_mismatch) catch |err| return err;
    #expect(if (verify_chain(&chain, &roots, "basalt.test", 1500000000)) |_| false else |e| e == error.certificate_expired) catch |err| return err;
    const leaf_only = [_]Certificate{leaf};
    #expect(if (verify_chain(&leaf_only, &roots, "basalt.test", now)) |_| false else |e| e == error.unknown_issuer) catch |err| return err;
    const no_roots = Roots{ .certs = &.{} };
    #expect(if (verify_chain(&chain, &no_roots, "basalt.test", now)) |_| false else |e| e == error.unknown_issuer) catch |err| return err;
    // 坏的 DER
    #expect(if (Certificate.parse(leaf_der[0..^1])) |_| false else |_| true) catch |err| return err;
    #expect(dns_match("*.example.com", "a.example.com") and !dns_match("*.com", "example.com") and !dns_match("*.example.com", "example.com")) catch |err| return err;
}
