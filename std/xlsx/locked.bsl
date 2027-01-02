//*
加了打开密码的 .xlsx（[MS-OFFCRYPTO]）：外面不是 zip，是一个 OLE 复合文档（CFB），里面两条流——EncryptionInfo 说钥匙怎么算，
EncryptedPackage 是锁着的那个 zip。两种都认：agile（2010 起，AES-CBC，XML 写的说明，散列十万遍）和 standard（2007，AES-ECB）。
只读。照 [MS-CFB]、[MS-OFFCRYPTO] 写，拿 msoffcrypto-tool 的样例对过。
*//

import std.core.base64;
import std.core.collections.{List};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text;
import std.core.xml;
import std.crypto;

/// 外面那层解开，给里面的 zip。.xls 这种老格式是 error.old_format
pub fn unlock(@arena a: mem.Allocator, bytes: []const u8, password: ?[]const u8) ![]const u8 {
    const c = try Compound.open(a, bytes);
    const info = try c.stream(a, "EncryptionInfo") ?? return error.old_format;
    const sealed = try c.stream(a, "EncryptedPackage") ?? return error.old_format;
    const typed = password ?? return error.needs_password;
    if (info.len < 8 or sealed.len < 8) return error.not_xlsx;
    const wide = utf16(a, typed);
    defer mem.wipe(wide);
    const minor = mem.read(u16, info[2..4], .little);
    const plain = if (minor == 4) try open_agile(a, info[8..], sealed[8..], wide)
        else if (minor == 2) try open_standard(a, info[8..], sealed[8..], wide)
        else return error.unsupported;
    const size = mem.read(u64, sealed[0..8], .little);
    return if (size > plain.len as u64) error.not_xlsx else plain[0 .. size as usize];
}

// 口令照 UTF-16 小端算
fn utf16(a: mem.Allocator, s: []const u8) []u8 {
    var out = List(u8).init(a);
    for unit in text.to_utf16(a, s) { out.append_slice(&mem.bytes_of(u16, unit, .little)); }
    return out.to_owned_slice();
}

// ---------------------------------------------------------------- agile

// 一把钥匙、一段内容用的那几样
const Params = struct {
    salt: []const u8,
    key_len: usize,
    hash: Hash,

    fn of(a: mem.Allocator, n: *const xml.Node) !Params {
        if ((n.attr("cipherAlgorithm") ?? "") != "AES" or (n.attr("cipherChaining") ?? "") != "ChainingModeCBC")
            return error.unsupported;
        const bits = fmt.parse_int(usize, n.attr("keyBits") ?? "") catch return error.not_xlsx;
        if (bits not in .{ 128, 192, 256 }) return error.unsupported;
        return .{
            .salt = try decoded(a, n, "saltValue"), .key_len = bits / 8,
            .hash = switch (n.attr("hashAlgorithm") ?? "") {
                "SHA1", "SHA-1" => .sha1, "SHA256" => .sha256, "SHA384" => .sha384, "SHA512" => .sha512,
                else => return error.unsupported,
            }
        };
    }

    // 散列出来的长了截断、短了补 0x36
    fn fit(self: *const Params, d: []const u8) [32]u8 {
        var out: [32]u8 = #splat([32]u8, 0x36);
        const n = #min(d.len, self.key_len);
        mem.copy(out[0..n], d[0..n]);
        return out;
    }

    fn decrypt(self: *const Params, out: []u8, in: []const u8, key: *const [32]u8, iv: [16]u8) void {
        var chain = iv;
        switch (self.key_len) {
            16 => crypto.Aes128Cbc.decrypt_blocks(out, in, &chain, key[0..16].*),
            24 => crypto.AesCbc(crypto.AesKey192).decrypt_blocks(out, in, &chain, key[0..24].*),
            else => crypto.Aes256Cbc.decrypt_blocks(out, in, &chain, key.*),
        }
    }
};

const Hash = enum { sha1, sha256, sha384, sha512 };

// 几段接起来的散列，写进 out，给写了的那段
fn digest(h: Hash, out: *[64]u8, parts: []const []const u8) []u8 {
    return switch (h) {
        .sha1 => digest_by(crypto.Sha1, out, parts),
        .sha256 => digest_by(crypto.Sha256, out, parts),
        .sha384 => digest_by(crypto.Sha384, out, parts),
        .sha512 => digest_by(crypto.Sha512, out, parts),
    };
}

fn digest_by(H: type, out: *[64]u8, parts: []const []const u8) []u8 {
    var h = H.init();
    for p in parts { h.update(p); }
    const d = h.final();
    mem.copy(out[0..d.len], &d);
    return out[0..d.len];
}

// 口令 → 散列很多遍
fn spun(h: Hash, out: *[64]u8, salt: []const u8, wide: []const u8, times: u32) []u8 {
    var d = digest(h, out, &.{ salt, wide });
    for i in [0..times) { d = digest(h, out, &.{ &mem.bytes_of(u32, i, .little), d }); }
    return d;
}

fn decoded(a: mem.Allocator, n: *const xml.Node, name: []const u8) ![]u8 {
    const s = n.attr(name) ?? return error.not_xlsx;
    const out = mem.alloc(a, u8, base64.max_decoded_len(s.len));
    return out[0 .. base64.decode(out, s) catch return error.not_xlsx];
}

fn open_agile(a: mem.Allocator, info: []const u8, sealed: []const u8, wide: []const u8) ![]u8 {
    const root = xml.parse(a, info) catch return error.not_xlsx;
    const key_data = root.child("keyData") ?? return error.not_xlsx;
    const content = try Params.of(a, key_data);
    const lock = for_password(root) ?? return error.unsupported; // 拿证书锁的
    const p = try Params.of(a, lock);
    const times = fmt.parse_int(u32, lock.attr("spinCount") ?? "") catch return error.not_xlsx;
    if (times > 10_000_000) return error.unsupported; // 文件里写的数，不能照它转一天
    var iv: [16]u8 = #splat([16]u8, 0x36);
    const some = #min(p.salt.len, 16);
    mem.copy(iv[0..some], p.salt[0..some]);
    var room: [64]u8 = undefined;
    const d = spun(p.hash, &room, p.salt, wide, times);
    const part = |use: *const [8]u8, name: []const u8| => {
        const in = try decoded(a, lock, name);
        if (in.len % 16 != 0 or in.len == 0) return error.not_xlsx;
        var own: [64]u8 = undefined;
        const key = p.fit(digest(p.hash, &own, &.{ d, use }));
        p.decrypt(in, in, &key, iv);
        return in;
    };
    const said = try part("\xfe\xa7\xd2\x76\x3b\x4b\x9e\x79", "encryptedVerifierHashInput");
    const want = try part("\xd7\xaa\x0f\x6d\x30\x61\x34\x4e", "encryptedVerifierHashValue");
    var own: [64]u8 = undefined;
    const got = digest(p.hash, &own, &.{said});
    if (want.len < got.len or !crypto.timing_safe_eql(got, want[0..got.len])) return error.wrong_password;
    const raw = try part("\x14\x6e\x0b\xe7\xab\xac\xd0\xd6", "encryptedKeyValue");
    if (raw.len < content.key_len) return error.not_xlsx;
    const key = content.fit(raw[0..content.key_len]);

    // 4096 个字节一段，每段自己的向量
    const out = mem.alloc(a, u8, sealed.len / 16 * 16);
    var at: usize = 0;
    var segment: u32 = 0;
    while (at < out.len) : (segment += 1) {
        const n = #min(4096, out.len - at);
        const v = digest(content.hash, &own, &.{ content.salt, &mem.bytes_of(u32, segment, .little) });
        content.decrypt(out[at..][0..n], sealed[at..][0..n], &key, v[0..16].*);
        at += n;
    }
    return out;
}

fn for_password(root: *const xml.Node) ?*const xml.Node {
    for n in root.all() {
        if (n.local_name() == "encryptedKey" and n.attr("encryptedVerifierHashInput") != null) return n;
    }
    return null;
}

// ---------------------------------------------------------------- standard

fn open_standard(a: mem.Allocator, info: []const u8, sealed: []const u8, wide: []const u8) ![]u8 {
    var r = io.BytesReader.init(info);
    const head = io.BytesReader.init(try r.take(try r.int(u32, .little)));
    var h = head;
    try h.skip(8); // 标志、多出来的
    const cipher = try h.int(u32, .little);
    const hash = try h.int(u32, .little);
    const key_len = try h.int(u32, .little) as usize / 8;
    if (cipher not in .{ 0x660e, 0x660f, 0x6610 } or hash not in .{ 0, 0x8004 } or key_len not in .{ 16, 24, 32 })
        return error.unsupported; // RC4 的
    const salt = try r.take(try r.int(u32, .little));
    const said = try r.array(16);
    _ = try r.int(u32, .little);
    const want = try r.array(32);
    var room: [64]u8 = undefined;
    var own: [64]u8 = undefined;
    const d = digest(.sha1, &own, &.{ spun(.sha1, &room, salt, wide, 50000), "\x00\x00\x00\x00" });
    var derived: [40]u8 = undefined;
    for fill, k in ([2]u8{ 0x36, 0x5c }), [0..) {
        var pad: [64]u8 = #splat([64]u8, fill);
        for x, *y in d, pad[0..d.len] { y.* ^= x; }
        mem.copy(derived[20 * k ..][0..20], &crypto.Sha1.hash(&pad));
    }
    const aes = crypto.AesInverse.init(&switch (key_len) {
        16 => crypto.AesKey.init128(&derived[0..16].*),
        24 => crypto.AesKey.init192(&derived[0..24].*),
        else => crypto.AesKey.init256(&derived[0..32].*),
    });
    const check = crypto.Sha1.hash(&aes.decrypt_block(said));
    var told: [32]u8 = undefined;
    mem.copy(told[0..16], &aes.decrypt_block(want[0..16].*));
    mem.copy(told[16..], &aes.decrypt_block(want[16..32].*));
    if (!crypto.timing_safe_eql(&check, told[0..20])) return error.wrong_password;
    const out = mem.alloc(a, u8, sealed.len / 16 * 16);
    for i in [0 .. out.len / 16) { mem.copy(out[16 * i ..][0..16], &aes.decrypt_block(sealed[16 * i ..][0..16].*)); }
    return out;
}

// ---------------------------------------------------------------- 复合文档

// 一个文件里的小文件系统：扇区、一张“下一个扇区是谁”的表；不到 4096 字节的流放在 64 字节一格的小扇区里
const Compound = struct {
    bytes: []const u8,
    shift: u5, // 扇区多大：512、4096
    next: []const u32,
    small_next: []const u32,
    small: []const u8, // 小扇区都在这
    dir: []const u8,

    const end: u32 = 0xffff_fffa; // 从这起都不是扇区号

    fn open(@arena a: mem.Allocator, bytes: []const u8) !Compound {
        if (bytes.len < 512 or !bytes.starts_with("\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")) return error.not_xlsx;
        const shift = word(u16, bytes, 30);
        if (shift not in .{ 9, 12 } or word(u16, bytes, 32) != 6) return error.not_xlsx;
        var c = Compound{ .bytes, .shift = shift as u5, .next = &.{}, .small_next = &.{}, .small = "", .dir = "" };
        // 表自己在哪几个扇区：头里列着 109 个，再多的一串串接着
        var table = List(u32).init(a);
        for i in [0 as usize .. 109) { const s = word(u32, bytes, 76 + 4 * i); if (s < end) table.push(s); }
        var more = word(u32, bytes, 68);
        while (more < end and table.len() * 4 <= bytes.len) {
            const s = try c.sector(more);
            const n = s.len / 4 - 1;
            for i in [0..n) { const x = word(u32, s, 4 * i); if (x < end) table.push(x); }
            more = word(u32, s, 4 * n);
        }
        var next = List(u32).init(a);
        for s in table.items {
            const x = try c.sector(s);
            for i in [0 .. x.len / 4) { next.push(word(u32, x, 4 * i)); }
        }
        c.next = next.items;
        c.dir = try c.chain(a, word(u32, bytes, 48));
        const links = try c.chain(a, word(u32, bytes, 60));
        const small = mem.alloc(a, u32, links.len / 4);
        for *x, i in small, [0..) { x.* = word(u32, links, 4 * i); }
        c.small_next = small;
        if (c.dir.len >= 128) c.small = try c.chain(a, word(u32, c.dir, 116)); // 根那一项
        return c;
    }

    fn sector(self: *const Compound, n: u32) ![]const u8 {
        const size = (1 as usize) << self.shift;
        const at = (n as usize + 1) * size;
        if (at >= self.bytes.len) return error.not_xlsx;
        return self.bytes[at..#min(at + size, self.bytes.len)];
    }

    // 一串扇区接起来
    fn chain(self: *const Compound, a: mem.Allocator, first: u32) ![]const u8 {
        var out = List(u8).init(a);
        var at = first;
        while (at < end) {
            if (out.len() > self.bytes.len or at as usize >= self.next.len) return error.not_xlsx; // 绕圈了
            out.append_slice(try self.sector(at));
            at = self.next[at];
        }
        return out.to_owned_slice();
    }

    fn stream(self: *const Compound, a: mem.Allocator, name: []const u8) !?[]const u8 {
        for i in [0 .. self.dir.len / 128) {
            const e = self.dir[128 * i ..][0..128];
            const n = word(u16, e, 64) as usize;
            if (e[66] != 2 or n != 2 * name.len + 2) continue; // 2 是流；长度连着末尾的零
            var same = true;
            for c, k in name, [0..) { if (word(u16, e, 2 * k) != c as u16) { same = false; break; } }
            if (!same) continue;
            const size = word(u32, e, 120) as usize;
            var at = word(u32, e, 116);
            if (size >= word(u32, self.bytes, 56) as usize) {
                const all = try self.chain(a, at);
                return if (all.len < size) error.not_xlsx else all[0..size];
            }
            var out = List(u8).init(a);
            while (out.len() < size) {
                const from = 64 * at as usize;
                if (at as usize >= self.small_next.len or from + 64 > self.small.len) return error.not_xlsx;
                out.append_slice(self.small[from .. from + 64]);
                at = self.small_next[at];
            }
            return out.to_owned_slice()[0..size];
        }
        return null;
    }
};

fn word(T: type, b: []const u8, at: usize) T { return mem.int_at(T, b, at, .little); }

// ---------------------------------------------------------------- 测试

import std.core.testing;

// openpyxl 写、msoffcrypto-tool 锁的（agile，AES-256，SHA-512，只转一千遍），口令是“口令 1”
const sample = #embed_file("testdata/locked.xlsx");

test "带打开密码的：解得开、没给、不对、改过的头" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try unlock(a, sample, "口令 1");
    try #expect(plain.len == 2632 and plain.starts_with("PK"));
    try #expect_error(error.needs_password, unlock(a, sample, null));
    try #expect_error(error.wrong_password, unlock(a, sample, "口令1"));
    try #expect_error(error.not_xlsx, unlock(a, sample[0..600], "口令 1"));
}

// 每三个字节改样本里的一处：前两个是哪里、后一个改成什么。扇区的表绕圈、指到外面去都不能崩、不能转个没完
fuzz "带打开密码的：改坏了的不崩" |data| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = mem.dupe(a, u8, sample);
    var at: usize = 0;
    while (at + 3 <= data.len) : (at += 3) {
        bytes[mem.read(u16, data[at..][0..2], .little) as usize % bytes.len] = data[at + 2];
    }
    _ = unlock(a, bytes, "口令 1") catch return;
}
