//*
带口令的 zip（zip.bsl 用）：

- WinZip 的 AES（AE-1、AE-2）：7-Zip、WinRAR、WinZip 加口令默认是它。读 128 / 192 / 256 位的，写 256 位的。
  一项是 盐 ‖ 两个核对的字节 ‖ 密文（计数器模式，计数器从 1 起、小端）‖ 十个字节的 HMAC-SHA1；钥匙是 PBKDF2-HMAC-SHA1 一千遍。
- PKWARE 的老办法（ZipCrypto）：只读。知道十几个字节的原文几分钟就破得开，不拿它写。Windows 资源管理器只认这一种。
*//

import std.core.mem;
import std.crypto.{AesCtr, AesKey, AesKey256, Hmac, Pbkdf2, Sha1, random_bytes, timing_safe_eql};

/// 一项是怎么锁着的
pub const Lock = union(enum) {
    none,
    old: u8, // ZipCrypto；口令对不对看解开的第十二个字节是不是它
    aes: u8, // 1、2、3：128、192、256 位
    other, // PKWARE 后来的那些：不认
};

pub const aes_method: u16 = 99; // 方法写着 99，真的方法在扩展里
pub const aes_extra: u16 = 0x9901;
pub const mac_len: usize = 10;

const Ctr = AesCtr(AesKey256, .little);

/// 锁着的一段，一边读一边解开：当 Reader 用
pub const Unlocked = struct {
    rest: []const u8,
    how: union(enum) { plain, old: OldCipher, aes: Ctr } = .plain,

    /// 没口令是 error.needs_password，口令不对是 error.wrong_password，密文被改过是 error.authentication_failed
    pub fn open(body: []const u8, lock: Lock, password: ?[]const u8) !Unlocked {
        if (lock == .none) return .{ .rest = body };
        const word = password ?? return error.needs_password;
        switch (lock) {
            .none => unreachable,
            .other => return error.unsupported,
            .old => |check| {
                if (body.len < 12) return error.truncated;
                var c = OldCipher.init(word);
                var head = body[0..12].*;
                c.open(&head, &head);
                if (head[11] != check) return error.wrong_password;
                return .{ .rest = body[12..], .how = .{ .old = c } };
            },
            .aes => |strength| {
                const salt = salt_len(strength);
                if (body.len < salt + 2 + mac_len) return error.truncated;
                const k = Keys.derive(word, body[0..salt], strength);
                if (!timing_safe_eql(&k.check, body[salt..][0..2])) return error.wrong_password;
                const sealed = body[salt + 2 .. body.len - mac_len];
                if (!timing_safe_eql(Hmac(Sha1).mac(&k.mac, sealed)[0..mac_len], body[body.len - mac_len ..]))
                    return error.authentication_failed;
                return .{ .rest = sealed, .how = .{ .aes = k.cipher } };
            },
        }
    }

    pub fn read(self: *Unlocked, buf: []u8) !usize {
        const n = #min(buf.len, self.rest.len);
        switch (self.how) {
            .plain => mem.copy(buf[0..n], self.rest[0..n]),
            .old => |*c| c.open(buf[0..n], self.rest[0..n]),
            .aes => |*c| c.xor(buf[0..n], self.rest[0..n]),
        }
        self.rest = self.rest[n..];
        return n;
    }
};

pub fn salt_len(strength: u8) usize { return 4 + 4 * strength as usize; }

pub const Keys = struct {
    cipher: Ctr,
    mac: [32]u8, // 前 key_len 个字节算数，后面是零：HMAC 里短的钥匙补零，一样
    check: [2]u8,

    pub fn derive(password: []const u8, salt: []const u8, strength: u8) Keys {
        const n = 8 + 8 * strength as usize;
        var all: [66]u8 = undefined;
        defer mem.wipe(&all);
        Pbkdf2(Sha1).derive(all[0 .. 2 * n + 2], password, salt, 1000);
        var out = Keys{
            .cipher = .{ .at = 1, .aes = switch (strength) {
                1 => AesKey.init128(&all[0..16].*),
                2 => AesKey.init192(&all[0..24].*),
                else => AesKey.init256(&all[0..32].*),
            } },
            .mac = #zero([32]u8), .check = all[2 * n ..][0..2].*
        };
        mem.copy(out.mac[0..n], all[n .. 2 * n]);
        return out;
    }
};

/// 写的那一头：先写 head()，再把内容一段段过 xor，最后写 tail()
pub const Locking = struct {
    salt: [16]u8,
    keys: Keys,
    mac: Hmac(Sha1),

    pub const extra: usize = 16 + 2 + mac_len; // 比原来长这么多

    pub fn init(password: []const u8) Locking {
        var salt: [16]u8 = undefined;
        random_bytes(&salt);
        const keys = Keys.derive(password, &salt, 3);
        return .{ .salt, .keys, .mac = .init(&keys.mac) };
    }

    pub fn head(self: *const Locking) [18]u8 {
        var out: [18]u8 = undefined;
        mem.copy(out[0..16], &self.salt);
        mem.copy(out[16..], &self.keys.check);
        return out;
    }

    pub fn xor(self: *Locking, out: []u8, in: []const u8) void {
        self.keys.cipher.xor(out, in);
        self.mac.update(out[0..in.len]);
    }

    pub fn tail(self: *Locking) [mac_len]u8 { return self.mac.final()[0..mac_len].*; }
};

// PKWARE 的流密码：三个 32 位的数，每个字节搅一下
const OldCipher = struct {
    k: [3]u32,

    fn init(password: []const u8) OldCipher {
        var c = OldCipher{ .k = .{ 0x12345678, 0x23456789, 0x34567890 } };
        for b in password { c.stir(b); }
        return c;
    }

    fn stir(self: *OldCipher, b: u8) void {
        self.k[0] = crc_step(self.k[0], b);
        self.k[1] = (self.k[1] +% (self.k[0] & 0xff)) *% 134775813 +% 1;
        self.k[2] = crc_step(self.k[2], (self.k[1] >> 24) as u8);
    }

    fn open(self: *OldCipher, out: []u8, in: []const u8) void {
        for x, *o in in, out {
            const t = #trunc(u16, self.k[2]) | 2;
            const b = x ^ #trunc(u8, (t *% (t ^ 1)) >> 8);
            self.stir(b);
            o.* = b;
        }
    }
};

const crc_table: [256]u32 = comptime make_table();

fn make_table() [256]u32 {
    var out: [256]u32 = undefined;
    for *x, i in &out, [0 as u32 ..) {
        var c = i;
        for _ in [0..8) { c = if (c & 1 != 0) c >> 1 ^ 0xedb88320 else c >> 1; }
        x.* = c;
    }
    return out;
}

fn crc_step(crc: u32, b: u8) u32 { return crc >> 8 ^ crc_table[#trunc(u8, crc) ^ b]; }
