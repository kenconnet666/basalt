//*
动态口令（TOTP，RFC 6238；HOTP，RFC 4226）：手机上的验证器（Google Authenticator、微软的、1Password）每 30 秒换一个的 6 位数。

    const secret = totp.new_secret(a);                              // 存进这个人的那一行（最好加密了存）
    const url = totp.Totp.of(secret).url(a, "小站", "zhang@example.com"); // 画成二维码给他扫
    const step = (try totp.Totp.of(secret).check("482913", time.unix(), last_step)) ?? return error.wrong_code;
    // step 存回去当下次的 last_step：同一个数不能用两回

前后各差一格（30 秒）也算对：手机的钟总有点偏。猜的次数要自己限（6 位数，连着猜一百万次就中了）。
*//
import std.core.base32;
import std.core.collections.{List};
import std.core.mem;
import .hash.sha1.{Sha1};
import .hash.sha2.{Sha256, Sha512};
import .kdf.{Hmac, random_bytes, timing_safe_eql};

/// 新的密钥（20 个随机字节），Base32 的写法：验证器里手工输的也是它
pub fn new_secret(a: mem.Allocator) []u8 {
    var raw: [20]u8 = undefined;
    random_bytes(&raw);
    return base32.encode(a, &raw);
}

pub const Hash = enum { sha1, sha256, sha512 };

pub const Totp = struct {
    secret: []const u8, // Base32
    digits: u8 = 6, // 6～8
    period: u32 = 30, // 几秒换一个
    hash: Hash = .sha1, // 好些验证器只认 sha1，别的写了也当没看见

    pub fn of(secret: []const u8) Totp { return .{ .secret }; }

    /// Unix 时间 at 那一刻的数，写进 buf："048213"。密钥不是 Base32 是 error.bad_encoding
    pub fn code(self: Totp, buf: *[8]u8, at: i64) ![]const u8 {
        return self.nth(buf, (at / self.period as i64) as u64);
    }

    /// 人输的数对不对：now 前后各一格里有一个对上，就给出是第几格；不对、那一格用过了（≤ used）是 null
    pub fn check(self: Totp, typed: []const u8, now: i64, used: u64 = 0) !?u64 {
        const here = (now / self.period as i64) as u64;
        var clean: [8]u8 = undefined;
        var n: usize = 0;
        for c in typed { // "482 913" 也认
            if (c in .{ ' ', '-' }) continue;
            if (n == clean.len) return null;
            clean[n] = c;
            n += 1;
        }
        var found: ?u64 = null;
        for step in [here -| 1 .. here + 2) {
            var buf: [8]u8 = undefined;
            if (timing_safe_eql(try self.nth(&buf, step), clean[0..n]) and step > used) found = step;
        }
        return found;
    }

    /// 给验证器扫的网址（画成二维码）：otpauth://totp/小站:zhang@example.com?secret=…
    pub fn url(self: Totp, a: mem.Allocator, issuer: []const u8, account: []const u8) []u8 {
        var out = List(u8).init(a);
        out.append_slice("otpauth://totp/");
        percent(&out, issuer);
        out.push(':');
        percent(&out, account);
        out.append_slice("?secret=");
        for c in self.secret { if (c not in .{ ' ', '-', '=' }) out.push(c); }
        out.append_slice("&issuer=");
        percent(&out, issuer);
        if (self.hash != .sha1) out.print($"&algorithm={if (self.hash == .sha256) "SHA256" else "SHA512"}");
        if (self.digits != 6) out.print($"&digits={self.digits}");
        if (self.period != 30) out.print($"&period={self.period}");
        return out.to_owned_slice();
    }

    // 第 step 个（HOTP）
    fn nth(self: Totp, buf: *[8]u8, step: u64) ![]const u8 {
        if (self.digits not in [6..8]) return error.bad_digits;
        var room: [256]u8 = undefined;
        if (self.secret.len > room.len / 5 * 8) return error.secret_too_long; // 平常 32 个字；没有界的话外面来的长字让进程停在内存不够上
        var small = mem.FixedBuffer.init(&room);
        const key = try base32.decode(small.allocator(), self.secret);
        defer mem.wipe(&room);
        var msg: [8]u8 = undefined;
        mem.set_int_at(u64, &msg, 0, step, .big);
        return switch (self.hash) {
            .sha1 => cut(buf, &Hmac(Sha1).mac(key, &msg), self.digits),
            .sha256 => cut(buf, &Hmac(Sha256).mac(key, &msg), self.digits),
            .sha512 => cut(buf, &Hmac(Sha512).mac(key, &msg), self.digits),
        };
    }
};

// RFC 4226 第 5.3 节：最后半个字节说从哪取 31 位
fn cut(buf: *[8]u8, mac: []const u8, digits: u8) []const u8 {
    const at = (mac[^1] & 15) as usize;
    var x = mem.int_at(u32, mac, at, .big) & 0x7fff_ffff;
    var i = digits as usize;
    while (i != 0) {
        i -= 1;
        buf[i] = '0' + (x % 10) as u8;
        x /= 10;
    }
    return buf[0..digits];
}

fn percent(out: *List(u8), s: []const u8) void {
    for c in s {
        const safe = c in ['a'..'z'] or c in ['A'..'Z'] or c in ['0'..'9'] or c in .{ '-', '.', '_', '~', '@' };
        if (safe) out.push(c) else out.print($"%{c:02X}");
    }
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "RFC 6238 附录 B 的数" {
    const a = testing.allocator();
    var buf: [8]u8 = undefined;
    const digits = "1234567890".repeat(a, 7);
    defer mem.free(a, digits);
    for x in [_].{ i64, []const u8, []const u8, []const u8 }{
        .{ 59, "94287082", "46119246", "90693936" }, .{ 1111111109, "07081804", "68084774", "25091201" },
        .{ 1234567890, "89005924", "91819424", "93441116" }, .{ 20000000000, "65353130", "77737706", "47863826" }
    } {
        for h, want, n in [_]Hash{ .sha1, .sha256, .sha512 }, [_][]const u8{ x.1, x.2, x.3 }, [_]usize{ 20, 32, 64 } {
            const secret = base32.encode(a, digits[0..n]);
            defer mem.free(a, secret);
            const t = Totp{ .secret, .digits = 8, .hash = h };
            try #expect((try t.code(&buf, x.0)) == want);
        }
    }
}

test "验：前后差一格也对、用过的不行；扫的网址" {
    const a = testing.allocator();
    const secret = new_secret(a);
    defer mem.free(a, secret);
    const t = Totp.of(secret);
    var long: [500]u8 = undefined;
    mem.set(&long, 'A');
    var digits: [8]u8 = undefined;
    try #expect_error(error.secret_too_long, Totp.of(&long).nth(&digits, 1));
    var buf: [8]u8 = undefined;
    const now = 1_798_680_600;
    const code = try t.code(&buf, now);
    const step = (try t.check(code, now + 29)).!;
    try #expect(step == now / 30 and try t.check(code, now + 29, step) == null and try t.check(code, now + 90) == null);
    const spaced = [_][]const u8{ code[0..3], " ", code[3..] }.concat(a);
    defer mem.free(a, spaced);
    try #expect((try t.check(spaced, now)) != null
        and try t.check("", now) == null
        and try t.check("123456789", now) == null);
    const url = Totp.of("JBSW Y3DP").url(a, "小站", "zhang@example.com");
    defer mem.free(a, url);
    try #expect(url == "otpauth://totp/%E5%B0%8F%E7%AB%99:zhang@example.com?secret=JBSWY3DP&issuer=%E5%B0%8F%E7%AB%99");
}
