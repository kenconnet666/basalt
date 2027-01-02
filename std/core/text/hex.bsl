//*
十六进制和字节互转（摘要、密钥、颜色、调试用的一段内存）。只是打印的直接写进插值里：$"{bytes:x}"（不用 import、不用缓冲）。

    var buf: [64]u8 = undefined;
    const s = hex.encode(&buf, "hi!");           // "686921"
    const n = try hex.decode(&buf, "68 69 21");  // buf[0..n] 是 "hi!"：空白和 : - 跳过，大小写都认
    const t = hex.encode_alloc(a, bytes);        // 不知道多长的：从 a 分配；反过来 hex.decode_alloc(a, text)
*//

import std.core.mem;
import .ascii;

/// 编码进 out（要 data.len 的两倍那么长），小写，返回写了的那段
@also_called("hexlify", "to_hex", "encode_to_string", "bytes_to_hex")
pub fn encode(out: []u8, data: []const u8) []u8 {
    for x, i in data, [0..) {
        out[2 * i] = digit(x >> 4);
        out[2 * i + 1] = digit(x & 15);
    }
    return out[0 .. 2 * data.len];
}

/// 同 encode，结果从 a 分配
@also_called("alloc_encode", "encode_owned")
pub fn encode_alloc(a: mem.Allocator, data: []const u8) []u8 {
    return encode(mem.alloc(a, u8, 2 * data.len), data);
}

// 0～15 的一位；不查表、没有分支，循环能成批算
fn digit(v: u8) u8 {
    return v + '0' + (if (v > 9) 'a' - '0' - 10 else 0);
}

/// 解码进 out（text.len / 2 总够），返回写了几个字节。空白、: 和 - 跳过（指纹、UUID 的写法）；别的字符、单出来的一位报 invalid_hex
@also_called("unhexlify", "from_hex", "fromhex", "decode_string", "hex_to_bytes")
pub fn decode(out: []u8, text: []const u8) !usize {
    var n: usize = 0;
    var high: ?u8 = null;
    for c in text {
        const v = ascii.hex_value(c) ?? {
            if (high != null or !(ascii.is_space(c) or c == ':' or c == '-')) return error.invalid_hex;
            continue;
        };
        if (high) |h| {
            if (n == out.len) return error.no_space;
            out[n] = h << 4 | v;
            n += 1;
            high = null;
        } else high = v;
    }
    return if (high != null) error.invalid_hex else n;
}

/// 同 decode，结果从 a 分配
@also_called("alloc_decode", "decode_owned")
pub fn decode_alloc(a: mem.Allocator, text: []const u8) ![]u8 {
    const out = mem.alloc(a, u8, text.len / 2);
    errdefer mem.free(a, out);
    return mem.realloc(a, out, try decode(out, text));
}

import std.core.testing;

test "十六进制：来回一样，分隔的、大写的都认；写错的、单出来的一位报错" {
    var text: [512]u8 = undefined;
    var back: [256]u8 = undefined;
    var all: [256]u8 = undefined;
    for *b, i in &all, [0..) { b.* = i as u8; }
    const s = encode(&text, &all);
    try #expect(s.len == 512 and s.starts_with("000102") and s.ends_with("fdfeff"));
    try #expect(back[0..try decode(&back, s)] == all[0..]);
    try #expect(back[0..try decode(&back, "DE:ad-be EF\n")] == "\xde\xad\xbe\xef");
    try #expect(try decode(&back, "") == 0);
    try #expect_error(error.invalid_hex, decode(&back, "abc"));
    const a = testing.allocator();
    const own = encode_alloc(a, &all);
    defer mem.free(a, own);
    const same = try decode_alloc(a, own);
    defer mem.free(a, same);
    try #expect(own == s and same == all[0..]);
    try #expect_error(error.invalid_hex, decode_alloc(a, "abx0"));
    try #expect_error(error.invalid_hex, decode(&back, "a b"));
    try #expect_error(error.invalid_hex, decode(&back, "zz"));
    try #expect_error(error.no_space, decode(back[0..1], "abcd"));
}
