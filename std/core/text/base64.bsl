//*
Base64（RFC 4648 第 4 节的标准字母表，补 =）：编码、解码；解码时跳过空白（PEM、MIME 的换行），别的字符、= 的位置不对报错。
URL 用的字母表（- _、不补 =）用 encode_url / decode_url。

    var buf: [64]u8 = undefined;
    const s = base64.encode(&buf, "hello");           // "aGVsbG8="
    const n = try base64.decode(&buf, "aGVsbG8=");    // buf[0..n] 是 "hello"
    const t = base64.encode_alloc(a, bytes);          // 不知道多长的：从 a 分配；反过来 base64.decode_alloc(a, text)
*//

import std.core.mem;

const std_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const url_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

// 编码后的长度（补 = 的）
pub fn encoded_len(n: usize) usize {
    return n.div_ceil(3) * 4;
}

// 解码后最多的长度
pub fn max_decoded_len(n: usize) usize {
    return n / 4 * 3 + 3;
}

fn encode_with(out: []u8, data: []const u8, alphabet: []const u8, pad: bool) []u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i + 3 <= data.len) : (i += 3) {
        const v = (data[i] as u32) << 16 | (data[i + 1] as u32) << 8 | (data[i + 2] as u32);
        out[o] = alphabet[v >> 18];
        out[o + 1] = alphabet[(v >> 12) & 63];
        out[o + 2] = alphabet[(v >> 6) & 63];
        out[o + 3] = alphabet[v & 63];
        o += 4;
    }
    const rest = data.len - i;
    if (rest > 0) {
        var v = (data[i] as u32) << 16;
        if (rest == 2) v |= (data[i + 1] as u32) << 8;
        out[o] = alphabet[v >> 18];
        out[o + 1] = alphabet[(v >> 12) & 63];
        o += 2;
        if (rest == 2) {
            out[o] = alphabet[(v >> 6) & 63];
            o += 1;
        }
        if (pad) {
            while (o % 4 != 0) : (o += 1) out[o] = '=';
        }
    }
    return out[0..o];
}

// 编码进 out（要 encoded_len(data.len) 那么长），返回写了的那段
pub fn encode(out: []u8, data: []const u8) []u8 {
    return encode_with(out, data, std_alphabet, true);
}

/// 同 encode，结果从 a 分配
@also_called("alloc_encode", "encode_owned", "encode_to_string", "b64encode")
pub fn encode_alloc(a: mem.Allocator, data: []const u8) []u8 {
    return encode(mem.alloc(a, u8, encoded_len(data.len)), data);
}

/// 同 encode_url，结果从 a 分配
@also_called("urlsafe_b64encode")
pub fn encode_url_alloc(a: mem.Allocator, data: []const u8) []u8 {
    const out = mem.alloc(a, u8, encoded_len(data.len));
    return mem.realloc(a, out, encode_url(out, data).len);
}

// URL 和文件名用的字母表、不补 =（RFC 4648 第 5 节）
pub fn encode_url(out: []u8, data: []const u8) []u8 {
    return encode_with(out, data, url_alphabet, false);
}

fn value(c: u8, url: bool) ?u32 {
    if (c >= 'A' and c <= 'Z') return c - 'A';
    if (c >= 'a' and c <= 'z') return (c - 'a') as u32 + 26;
    if (c >= '0' and c <= '9') return (c - '0') as u32 + 52;
    if (c == (if (url) '-' else '+')) return 62;
    if (c == (if (url) '_' else '/')) return 63;
    return null;
}

fn decode_with(out: []u8, text: []const u8, url: bool) !usize {
    var acc: u32 = 0;
    var bits: u32 = 0;
    var o: usize = 0;
    var pads: usize = 0;
    var count: usize = 0; // 有效字符（不算空白）
    for c in text {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        if (c == '=') {
            pads += 1;
            count += 1;
            continue;
        }
        if (pads > 0) return error.invalid_base64; // = 后面不能再有字符
        const v = value(c, url) ?? return error.invalid_base64;
        acc = acc << 6 | v;
        bits += 6;
        count += 1;
        if (bits >= 8) {
            bits -= 8;
            if (o == out.len) return error.no_space;
            out[o] = #trunc(u8, acc >> (bits as u5));
            o += 1;
        }
    }
    if (pads > 2 or (pads > 0 and count % 4 != 0)) return error.invalid_base64;
    if (!url and pads == 0 and count % 4 != 0) return error.invalid_base64;
    if (count % 4 == 1) return error.invalid_base64;
    // 剩下的不足一个字节的位要是 0
    if (acc & ((1 as u32) << (bits as u5)) - 1 != 0) return error.invalid_base64;
    return o;
}

// 解码进 out，返回写了几个字节
pub fn decode(out: []u8, text: []const u8) !usize {
    return decode_with(out, text, false);
}

pub fn decode_url(out: []u8, text: []const u8) !usize {
    return decode_with(out, text, true);
}

/// 同 decode，结果从 a 分配
@also_called("alloc_decode", "decode_owned", "b64decode")
pub fn decode_alloc(a: mem.Allocator, text: []const u8) ![]u8 {
    const out = mem.alloc(a, u8, max_decoded_len(text.len));
    errdefer mem.free(a, out);
    return mem.realloc(a, out, try decode(out, text));
}

/// 同 decode_url，结果从 a 分配
@also_called("urlsafe_b64decode")
pub fn decode_url_alloc(a: mem.Allocator, text: []const u8) ![]u8 {
    const out = mem.alloc(a, u8, max_decoded_len(text.len));
    errdefer mem.free(a, out);
    return mem.realloc(a, out, try decode_url(out, text));
}

import std.core.testing;

test "base64：要多少自己分配的那几个；写错的不漏" {
    const a = testing.allocator();
    for text in [_][]const u8{ "", "f", "foobar", "\xff\xfe\xfd\xfb" } {
        const x = encode_alloc(a, text);
        defer mem.free(a, x);
        const y = encode_url_alloc(a, text);
        defer mem.free(a, y);
        const back = try decode_alloc(a, x);
        defer mem.free(a, back);
        const also = try decode_url_alloc(a, y);
        defer mem.free(a, also);
        try #expect(back == text and also == text and !y.contains("=") and !y.contains("/"));
    }
    try #expect_error(error.invalid_base64, decode_alloc(a, "Zm9v*mFy"));
}

test "base64：RFC 4648 的例子、URL 的字母表、空白、写错的" {
    var buf: [64]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "", "" },
        .{ "f", "Zg==" },
        .{ "fo", "Zm8=" },
        .{ "foo", "Zm9v" },
        .{ "foob", "Zm9vYg==" },
        .{ "fooba", "Zm9vYmE=" },
        .{ "foobar", "Zm9vYmFy" }
    };
    for c in cases {
        try #expect(encode(&buf, c[0]) == c[1]);
        var back: [16]u8 = undefined;
        const n = try decode(&back, c[1]);
        try #expect(back[0..n] == c[0]);
    }
    const raw = [_]u8{ 0xfb, 0xff, 0xbf };
    try #expect(encode(&buf, &raw) == "+/+/");
    try #expect(encode_url(&buf, &raw) == "-_-_");
    var back: [16]u8 = undefined;
    try #expect((try decode(&back, "Zm9v\r\nYmFy\n")) == 6);
    try #expect((try decode_url(&back, "Zm9vYg")) == 4);
    try #expect(if (decode(&back, "Zm9v!")) |_| false else |_| true);
    try #expect(if (decode(&back, "Zg=a")) |_| false else |_| true);
    try #expect(if (decode(&back, "Zh==")) |_| false else |_| true); // 多出来的位不是 0
    try #expect(if (decode(&back, "Zm9vY")) |_| false else |_| true);
}
