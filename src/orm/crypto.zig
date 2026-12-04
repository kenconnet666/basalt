//! 列加密：AES-CBC / SM4-CBC（PKCS#7 填充，密文是 Base64），可分段搜索，和加密列的列类型 `Encrypted`。
//!
//! 密钥是运行期的（来自环境变量、密钥服务），启动时登记到密钥表；列类型只写密钥的名字和是否可分段：
//!
//! ```zig
//! pub const Phone = orm.Encrypted(.{ .key = "phone", .searchable = true });
//! const User = struct { id: i64, phone: Phone };
//! try orm.crypto.setKey("phone", .{ .alg = .aes, .key = key, .iv = iv }); // 启动时
//! chain.from(User).where(.{u.phone.contains("8888")})                  // 搜索词加密后在密文里找
//! ```
//!
//! 可分段（searchable）同 easy-query-ts 的 `searchable: true`（Java 版的 AbstractSupportEmojiAesBase64EncryptionStrategy）：
//! 明文从每个字符起取满 4 个单位（中文、emoji 算 2 个）切成重叠的段，每段单独加密再拼起来，
//! 至少 4 个单位的搜索词的密文一定是整段密文的一部分。分段、权重、Base64 都和它们一致，同样的密钥读得了它们写的数据。
//! 代价是密文变长（每个字符 24 个字符），固定 IV 也会暴露相同的片段。
//!
//! AES 的密钥是 16 / 32 字节（AES-128 / 256；Zig 标准库没有 AES-192，24 字节的密钥报错），SM4 是 16 字节，IV 都是 16 字节。

const std = @import("std");
const orm = @import("orm.zig");
const typed = @import("../typed.zig");
const jsonc = @import("../jsonc.zig");
const Allocator = std.mem.Allocator;
const Value = orm.Value;

pub const Alg = enum { aes, sm4 };

pub const Key = struct {
    alg: Alg,
    key: []const u8,
    iv: []const u8,
};

pub const KeyError = error{ InvalidKeyLength, InvalidIvLength, TooManyKeys };
pub const CipherError = error{ MissingKey, InvalidCipherText, InvalidUtf8, OutOfMemory };

// ───────── 密钥表 ─────────

/// 一把登记过的密钥：加密上下文在登记时就扩展好
const Entry = struct {
    name: []const u8,
    cipher: Cipher,
    iv: [16]u8,
};

const max_keys = 32;
var entries: [max_keys]Entry = undefined;
var entry_count: usize = 0;

/// 登记（或换掉）一把密钥。长度不对直接报错。启动时登记，不和查询并发（密钥表不加锁）；name 要活得比密钥表久（一般是字面量）
pub fn setKey(name: []const u8, k: Key) KeyError!void {
    const e: Entry = .{ .name = name, .cipher = try .init(k.alg, k.key), .iv = if (k.iv.len == 16) k.iv[0..16].* else return error.InvalidIvLength };
    for (entries[0..entry_count]) |*old| if (std.mem.eql(u8, old.name, name)) {
        old.* = e;
        return;
    };
    if (entry_count == max_keys) return error.TooManyKeys;
    entries[entry_count] = e;
    entry_count += 1;
}

fn lookup(name: []const u8) CipherError!*const Entry {
    for (entries[0..entry_count]) |*e| if (std.mem.eql(u8, e.name, name)) return e;
    return error.MissingKey;
}

// ───────── 加密 / 解密 ─────────

/// 用密钥 name 加密。searchable：分段各自加密再拼起来
pub fn encrypt(arena: Allocator, name: []const u8, plain: []const u8, searchable: bool) CipherError![]const u8 {
    const e = try lookup(name);
    if (!searchable) return encryptOne(arena, e, plain);
    var out: std.ArrayList(u8) = .empty;
    var it: Segments = try .init(plain);
    while (it.next()) |seg| try out.appendSlice(arena, try encryptOne(arena, e, seg));
    return out.items;
}

/// encrypt 的反过程
pub fn decrypt(arena: Allocator, name: []const u8, text: []const u8, searchable: bool) CipherError![]const u8 {
    const e = try lookup(name);
    if (!searchable) return decryptOne(arena, e, text);
    // 每段加密后正好一组（16 字节，Base64 是 24 个字符）；前面的段只取第一个字符，最后一段取全部
    if (text.len % segment_cipher_len != 0 or text.len == 0) return error.InvalidCipherText;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < text.len) : (at += segment_cipher_len) {
        const piece = try decryptOne(arena, e, text[at..][0..segment_cipher_len]);
        const last = at + segment_cipher_len == text.len;
        const take = if (last or piece.len == 0) piece.len else std.unicode.utf8ByteSequenceLength(piece[0]) catch return error.InvalidUtf8;
        if (take > piece.len) return error.InvalidUtf8;
        try out.appendSlice(arena, piece[0..take]);
    }
    return out.items;
}

const segment_cipher_len = 24;

fn encryptOne(arena: Allocator, e: *const Entry, plain: []const u8) CipherError![]const u8 {
    const blocks = plain.len / 16 + 1;
    const buf = try arena.alloc(u8, blocks * 16);
    @memcpy(buf[0..plain.len], plain);
    const pad: u8 = @intCast(buf.len - plain.len);
    @memset(buf[plain.len..], pad);
    var prev = e.iv;
    for (0..blocks) |i| {
        const blk = buf[i * 16 ..][0..16];
        for (blk, prev) |*b, p| b.* ^= p;
        e.cipher.encryptBlock(blk, blk);
        prev = blk.*;
    }
    const enc = std.base64.standard.Encoder;
    const out = try arena.alloc(u8, enc.calcSize(buf.len));
    return enc.encode(out, buf);
}

fn decryptOne(arena: Allocator, e: *const Entry, text: []const u8) CipherError![]const u8 {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(text) catch return error.InvalidCipherText;
    if (n == 0 or n % 16 != 0) return error.InvalidCipherText;
    const buf = try arena.alloc(u8, n);
    dec.decode(buf, text) catch return error.InvalidCipherText;
    var prev = e.iv;
    for (0..n / 16) |i| {
        const blk = buf[i * 16 ..][0..16];
        const c = blk.*;
        e.cipher.decryptBlock(blk, blk);
        for (blk, prev) |*b, p| b.* ^= p;
        prev = c;
    }
    const pad = buf[n - 1];
    if (pad == 0 or pad > 16) return error.InvalidCipherText;
    for (buf[n - pad ..]) |b| if (b != pad) return error.InvalidCipherText;
    return buf[0 .. n - pad];
}

// ───────── 分段 ─────────

/// 一个窗口满多少个单位
const window = 4;

/// 明文切成重叠的窗口：从每个字符起取到满 4 个单位为止，取到末尾就停（同 Java 版 getStringSafeCharSegments）。
/// 空串是一段空串。段是明文的切片
pub const Segments = struct {
    plain: []const u8,
    at: usize = 0,
    done: bool = false,

    pub fn init(plain: []const u8) CipherError!Segments {
        if (!std.unicode.utf8ValidateSlice(plain)) return error.InvalidUtf8;
        return .{ .plain = plain };
    }

    pub fn next(s: *Segments) ?[]const u8 {
        if (s.done) return null;
        if (s.plain.len == 0) {
            s.done = true;
            return s.plain;
        }
        var units: u32 = 0;
        var j = s.at;
        while (j < s.plain.len and units < window) {
            const n = std.unicode.utf8ByteSequenceLength(s.plain[j]) catch unreachable;
            units += weight(std.unicode.utf8Decode(s.plain[j..][0..n]) catch unreachable);
            j += n;
        }
        const seg = s.plain[s.at..j];
        s.at += std.unicode.utf8ByteSequenceLength(s.plain[s.at]) catch unreachable;
        if ((j == s.plain.len and units <= window) or s.at >= s.plain.len) s.done = true;
        return seg;
    }
};

/// 一个字符占几个单位：UTF-16 里要代理对的（emoji 等）和中文字符、符号算 2，其余算 1（按 Java 版 isChinese 的 Unicode 区块）
fn weight(c: u21) u32 {
    if (c > 0xffff) return 2;
    const wide = (c >= 0x4e00 and c <= 0x9fff) or // CJK Unified Ideographs
        (c >= 0xf900 and c <= 0xfaff) or // CJK Compatibility Ideographs
        (c >= 0x3400 and c <= 0x4dbf) or // CJK Extension A
        (c >= 0x3000 and c <= 0x303f) or // CJK Symbols and Punctuation
        (c >= 0xff00 and c <= 0xffef) or // Halfwidth and Fullwidth Forms
        (c >= 0x2000 and c <= 0x206f); // General Punctuation
    return if (wide) 2 else 1;
}

// ───────── 分组密码 ─────────

const aes = std.crypto.core.aes;

const Cipher = union(enum) {
    aes128: struct { enc: aes.AesEncryptCtx(aes.Aes128), dec: aes.AesDecryptCtx(aes.Aes128) },
    aes256: struct { enc: aes.AesEncryptCtx(aes.Aes256), dec: aes.AesDecryptCtx(aes.Aes256) },
    sm4: Sm4,

    fn init(alg: Alg, key: []const u8) KeyError!Cipher {
        return switch (alg) {
            .aes => switch (key.len) {
                16 => blk: {
                    const enc = aes.Aes128.initEnc(key[0..16].*);
                    break :blk .{ .aes128 = .{ .enc = enc, .dec = .initFromEnc(enc) } };
                },
                32 => blk: {
                    const enc = aes.Aes256.initEnc(key[0..32].*);
                    break :blk .{ .aes256 = .{ .enc = enc, .dec = .initFromEnc(enc) } };
                },
                else => error.InvalidKeyLength,
            },
            .sm4 => if (key.len == 16) .{ .sm4 = .init(key[0..16].*) } else error.InvalidKeyLength,
        };
    }

    fn encryptBlock(c: *const Cipher, dst: *[16]u8, src: *const [16]u8) void {
        switch (c.*) {
            .aes128 => |*x| x.enc.encrypt(dst, src),
            .aes256 => |*x| x.enc.encrypt(dst, src),
            .sm4 => |*x| x.crypt(dst, src, false),
        }
    }

    fn decryptBlock(c: *const Cipher, dst: *[16]u8, src: *const [16]u8) void {
        switch (c.*) {
            .aes128 => |*x| x.dec.decrypt(dst, src),
            .aes256 => |*x| x.dec.decrypt(dst, src),
            .sm4 => |*x| x.crypt(dst, src, true),
        }
    }
};

/// SM4（GB/T 32907-2016）：32 轮的非平衡 Feistel，解密是轮密钥倒过来用。按标准文本写，查表实现（不抗缓存时序攻击）
const Sm4 = struct {
    rk: [32]u32,

    const sbox = [256]u8{
        0xD6, 0x90, 0xE9, 0xFE, 0xCC, 0xE1, 0x3D, 0xB7, 0x16, 0xB6, 0x14, 0xC2, 0x28, 0xFB, 0x2C, 0x05,
        0x2B, 0x67, 0x9A, 0x76, 0x2A, 0xBE, 0x04, 0xC3, 0xAA, 0x44, 0x13, 0x26, 0x49, 0x86, 0x06, 0x99,
        0x9C, 0x42, 0x50, 0xF4, 0x91, 0xEF, 0x98, 0x7A, 0x33, 0x54, 0x0B, 0x43, 0xED, 0xCF, 0xAC, 0x62,
        0xE4, 0xB3, 0x1C, 0xA9, 0xC9, 0x08, 0xE8, 0x95, 0x80, 0xDF, 0x94, 0xFA, 0x75, 0x8F, 0x3F, 0xA6,
        0x47, 0x07, 0xA7, 0xFC, 0xF3, 0x73, 0x17, 0xBA, 0x83, 0x59, 0x3C, 0x19, 0xE6, 0x85, 0x4F, 0xA8,
        0x68, 0x6B, 0x81, 0xB2, 0x71, 0x64, 0xDA, 0x8B, 0xF8, 0xEB, 0x0F, 0x4B, 0x70, 0x56, 0x9D, 0x35,
        0x1E, 0x24, 0x0E, 0x5E, 0x63, 0x58, 0xD1, 0xA2, 0x25, 0x22, 0x7C, 0x3B, 0x01, 0x21, 0x78, 0x87,
        0xD4, 0x00, 0x46, 0x57, 0x9F, 0xD3, 0x27, 0x52, 0x4C, 0x36, 0x02, 0xE7, 0xA0, 0xC4, 0xC8, 0x9E,
        0xEA, 0xBF, 0x8A, 0xD2, 0x40, 0xC7, 0x38, 0xB5, 0xA3, 0xF7, 0xF2, 0xCE, 0xF9, 0x61, 0x15, 0xA1,
        0xE0, 0xAE, 0x5D, 0xA4, 0x9B, 0x34, 0x1A, 0x55, 0xAD, 0x93, 0x32, 0x30, 0xF5, 0x8C, 0xB1, 0xE3,
        0x1D, 0xF6, 0xE2, 0x2E, 0x82, 0x66, 0xCA, 0x60, 0xC0, 0x29, 0x23, 0xAB, 0x0D, 0x53, 0x4E, 0x6F,
        0xD5, 0xDB, 0x37, 0x45, 0xDE, 0xFD, 0x8E, 0x2F, 0x03, 0xFF, 0x6A, 0x72, 0x6D, 0x6C, 0x5B, 0x51,
        0x8D, 0x1B, 0xAF, 0x92, 0xBB, 0xDD, 0xBC, 0x7F, 0x11, 0xD9, 0x5C, 0x41, 0x1F, 0x10, 0x5A, 0xD8,
        0x0A, 0xC1, 0x31, 0x88, 0xA5, 0xCD, 0x7B, 0xBD, 0x2D, 0x74, 0xD0, 0x12, 0xB8, 0xE5, 0xB4, 0xB0,
        0x89, 0x69, 0x97, 0x4A, 0x0C, 0x96, 0x77, 0x7E, 0x65, 0xB9, 0xF1, 0x09, 0xC5, 0x6E, 0xC6, 0x84,
        0x18, 0xF0, 0x7D, 0xEC, 0x3A, 0xDC, 0x4D, 0x20, 0x79, 0xEE, 0x5F, 0x3E, 0xD7, 0xCB, 0x39, 0x48,
    };

    const fk = [4]u32{ 0xa3b1bac6, 0x56aa3350, 0x677d9197, 0xb27022dc };

    /// CK 的第 i 个字的第 j 个字节是 (4i + j) * 7 mod 256
    const ck = blk: {
        var out: [32]u32 = undefined;
        for (&out, 0..) |*w, i| {
            w.* = 0;
            for (0..4) |j| w.* = w.* << 8 | @as(u32, @intCast((4 * i + j) * 7 % 256));
        }
        break :blk out;
    };

    fn tau(a: u32) u32 {
        var out: u32 = 0;
        inline for (0..4) |i| out |= @as(u32, sbox[@as(u8, @truncate(a >> (24 - 8 * i)))]) << (24 - 8 * i);
        return out;
    }

    fn init(key: [16]u8) Sm4 {
        var k: [36]u32 = undefined;
        for (0..4) |i| k[i] = std.mem.readInt(u32, key[i * 4 ..][0..4], .big) ^ fk[i];
        var s: Sm4 = undefined;
        for (0..32) |i| {
            const b = tau(k[i + 1] ^ k[i + 2] ^ k[i + 3] ^ ck[i]);
            k[i + 4] = k[i] ^ b ^ std.math.rotl(u32, b, 13) ^ std.math.rotl(u32, b, 23);
            s.rk[i] = k[i + 4];
        }
        return s;
    }

    fn crypt(s: *const Sm4, dst: *[16]u8, src: *const [16]u8, reverse: bool) void {
        var x: [36]u32 = undefined;
        for (0..4) |i| x[i] = std.mem.readInt(u32, src[i * 4 ..][0..4], .big);
        for (0..32) |i| {
            const b = tau(x[i + 1] ^ x[i + 2] ^ x[i + 3] ^ s.rk[if (reverse) 31 - i else i]);
            x[i + 4] = x[i] ^ b ^ std.math.rotl(u32, b, 2) ^ std.math.rotl(u32, b, 10) ^ std.math.rotl(u32, b, 18) ^ std.math.rotl(u32, b, 24);
        }
        for (0..4) |i| std.mem.writeInt(u32, dst[i * 4 ..][0..4], x[35 - i], .big);
    }
};

// ───────── 列类型 ─────────

pub const EncryptOpts = struct {
    /// 密钥表里的名字（setKey 登记的）
    key: []const u8,
    /// 可分段搜索：contains / startsWith / endsWith 能用（搜索词至少 4 个单位）
    searchable: bool = false,
};

/// 加密列：库里是密文（text），写入时加密、读出时解密，字段是明文 `text`。
/// 条件里和文字比：eq / ne 比密文；可分段的还能 contains / startsWith / endsWith（搜索词加密后 LIKE 密文）。
/// 大小比较、排序在密文上没有意义，编译期报错
pub fn Encrypted(comptime opts: EncryptOpts) type {
    return struct {
        text: []const u8,

        const Self = @This();
        pub const searchable = opts.searchable;
        pub const encrypted_key = opts.key;
        pub const column_type = .{ .postgres = "text", .mysql = "text" };

        pub fn of(text: []const u8) Self {
            return .{ .text = text };
        }

        pub fn acceptsOperand(comptime V: type) bool {
            return orm.isString(V);
        }

        pub fn eql(a: Self, b: Self) bool {
            return std.mem.eql(u8, a.text, b.text);
        }

        pub fn toSql(self: Self, arena: Allocator) !Value {
            return .{ .text = try encrypt(arena, opts.key, self.text, opts.searchable) };
        }

        pub fn fromSql(v: Value, arena: Allocator) !Self {
            if (v != .text) return error.TypeMismatch;
            return .{ .text = try decrypt(arena, opts.key, v.text, opts.searchable) };
        }

        /// 条件里的值（见 orm.Src.encode）：文字加密；按字面找的密文前后加 `%`（Base64 里没有 `% _ \`，不用转义）
        pub fn encodeOperand(arena: Allocator, v: Value, p: orm.Pattern) anyerror!Value {
            if (v != .text) return v;
            const c = try encrypt(arena, opts.key, v.text, opts.searchable);
            return .{ .text = switch (p) {
                .none => c,
                .prefix => try std.mem.concat(arena, u8, &.{ c, "%" }),
                .suffix => try std.mem.concat(arena, u8, &.{ "%", c }),
                .contains => try std.mem.concat(arena, u8, &.{ "%", c, "%" }),
            } };
        }

        /// JSON 里是明文字符串
        pub fn jsoncEncode(self: Self, e: *typed.Encoder) typed.Encoder.Error!void {
            try e.write(self.text);
        }

        pub fn jsoncDecode(d: *typed.Decoder, v: jsonc.Value) typed.DecodeError!Self {
            if (v.data != .string) return d.fail(v, "expected a string", .{});
            return .{ .text = v.data.string };
        }
    };
}

// ───────── 测试 ─────────

test "SM4 标准里的例子：加密一组、解回来" {
    const k = [16]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10 };
    const s: Sm4 = .init(k);
    var out: [16]u8 = undefined;
    s.crypt(&out, &k, false);
    try std.testing.expectEqualSlices(u8, &.{ 0x68, 0x1e, 0xdf, 0x34, 0xd2, 0x06, 0x96, 0x5e, 0x86, 0xb3, 0xe9, 0x4f, 0x53, 0x6e, 0x42, 0x46 }, &out);
    s.crypt(&out, &out, true);
    try std.testing.expectEqualSlices(u8, &k, &out);
}

const test_key = "1234567890abcdef";
const test_iv = "fedcba0987654321";

fn expectSegments(plain: []const u8, want: []const []const u8) !void {
    var it: Segments = try .init(plain);
    var i: usize = 0;
    while (it.next()) |seg| : (i += 1) {
        try std.testing.expect(i < want.len);
        try std.testing.expectEqualStrings(want[i], seg);
    }
    try std.testing.expectEqual(want.len, i);
}

// test/test/crypto.test.ts:12
test "切成重叠的窗口：满 4 个单位，中文与 emoji 算 2 个" {
    try expectSegments("abcdef", &.{ "abcd", "bcde", "cdef" });
    try expectSegments("中文ab", &.{ "中文", "文ab" });
    try expectSegments("a😀bc", &.{ "a😀b", "😀bc" });
    try expectSegments("ab", &.{"ab"});
    try expectSegments("", &.{""});
}

// test/test/crypto.test.ts:20
test "加密后能解回原文（含中文、emoji、空串），密文和 OpenSSL 的一致" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try setKey("t_aes", .{ .alg = .aes, .key = test_key, .iv = test_iv });
    try setKey("t_aes256", .{ .alg = .aes, .key = test_key ++ test_key, .iv = test_iv });
    try setKey("t_sm4", .{ .alg = .sm4, .key = test_key, .iv = test_iv });
    for ([_][]const u8{ "t_aes", "t_aes256", "t_sm4" }) |name| for ([_]bool{ false, true }) |searchable| {
        for ([_][]const u8{ "19876543210", "浙江省绍兴市越城区", "hi 😀 你好", "ab", "" }) |plain| {
            const c = try encrypt(arena, name, plain, searchable);
            try std.testing.expectEqualStrings(plain, try decrypt(arena, name, c, searchable));
        }
    };
    // 期望值是 Node 的 crypto（OpenSSL）算的
    try std.testing.expectEqualStrings("1VlfY7EpZCXkPFqC1AmdPg==", try encrypt(arena, "t_aes", "19876543210", false));
    try std.testing.expectEqualStrings("MmKiTFEfGWZ1MPd1Xqe2tIzA+NP8kdqIHaRGhP1oQn4=", try encrypt(arena, "t_aes256", "浙江省绍兴市越城区", false));
    try std.testing.expectEqualStrings("Lr4nVJ7NSceUsO7RDaVR1Q==", try encrypt(arena, "t_sm4", "19876543210", false));
    try std.testing.expectError(error.MissingKey, encrypt(arena, "nope", "x", false));
    try std.testing.expectError(error.InvalidCipherText, decrypt(arena, "t_sm4", "not base64!", false));
}

// test/test/crypto.test.ts:32
test "可分段时，搜索词的密文是整段密文的一部分" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try setKey("t_sm4", .{ .alg = .sm4, .key = test_key, .iv = test_iv });
    const whole = try encrypt(arena, "t_sm4", "19876543210", true);
    try std.testing.expect(std.mem.find(u8, whole, try encrypt(arena, "t_sm4", "8765", true)) != null);
    try std.testing.expect(std.mem.startsWith(u8, whole, try encrypt(arena, "t_sm4", "1987", true)));
    try std.testing.expectEqualStrings("FvGfEKr9vfwMCfph//i8Mw==", whole[0..24]);
    try std.testing.expect(std.mem.endsWith(u8, whole, try encrypt(arena, "t_sm4", "3210", true)));
    try std.testing.expect(std.mem.find(u8, whole, try encrypt(arena, "t_sm4", "9999", true)) == null);
}

// test/test/crypto.test.ts:41
test "密钥、IV 长度不对时直接报错" {
    try std.testing.expectError(error.InvalidKeyLength, setKey("t_bad", .{ .alg = .aes, .key = "short", .iv = test_iv }));
    try std.testing.expectError(error.InvalidKeyLength, setKey("t_bad", .{ .alg = .sm4, .key = test_key ++ test_key, .iv = test_iv }));
    try std.testing.expectError(error.InvalidIvLength, setKey("t_bad", .{ .alg = .aes, .key = test_key, .iv = "x" }));
    // 这边新增：Zig 标准库没有 AES-192
    try std.testing.expectError(error.InvalidKeyLength, setKey("t_bad", .{ .alg = .aes, .key = test_key ++ "12345678", .iv = test_iv }));
}
