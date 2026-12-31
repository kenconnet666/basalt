//*
Base32（RFC 4648 第 6 节：A～Z、2～7）：动态口令的密钥、给人念和抄的编号。解码不分大小写，空格、连字符、末尾的 = 跳过。

    const s = base32.encode(a, bytes);        // "JBSWY3DP"，不补 =（要的话第三个参数写 true）
    const b = try base32.decode(a, "jbsw y3dp");
*//
import std.core.mem;

const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

pub fn encode(a: mem.Allocator, data: []const u8, pad: bool = false) []u8 {
    const n = (data.len * 8).div_ceil(5);
    const out = mem.alloc(a, u8, if (pad) data.len.div_ceil(5) * 8 else n);
    for *c, i in out[0..n], [0..) {
        const at = i * 5;
        const two = (data[at / 8] as u32) << 8 | (if (at / 8 + 1 < data.len) data[at / 8 + 1] else 0);
        c.* = alphabet[two >> (11 - at % 8) as u5 & 31];
    }
    for *c in out[n..] { c.* = '='; }
    return out;
}

/// 有不是字母表里的字是 error.bad_encoding
pub fn decode(a: mem.Allocator, s: []const u8) ![]u8 {
    const out = mem.alloc(a, u8, s.len * 5 / 8 + 1);
    errdefer mem.free(a, out);
    var held: u32 = 0;
    var bits: u32 = 0;
    var n: usize = 0;
    for c in s.trim_end("= \r\n") {
        if (c in .{ ' ', '-' }) continue;
        const v = if (c in ['A'..'Z']) c - 'A' else if (c in ['a'..'z']) c - 'a' else if (c in ['2'..'7']) c - '2' + 26
            else return error.bad_encoding;
        held = held << 5 & 0xfff | v as u32;
        bits += 5;
        if (bits < 8) continue;
        bits -= 8;
        out[n] = (held >> bits as u5 & 0xff) as u8;
        n += 1;
    }
    if (bits >= 5) return error.bad_encoding; // 多出一个凑不成字节的
    return mem.realloc(a, out, n);
}

import std.core.testing;

test "RFC 4648 的例子，来回；抄写的样子" {
    const a = testing.allocator();
    for x in [_][3][]const u8{
        .{ "", "", "" },
        .{ "f", "MY", "MY======" },
        .{ "fo", "MZXQ", "MZXQ====" },
        .{ "foo", "MZXW6", "MZXW6===" },
        .{ "foob", "MZXW6YQ", "MZXW6YQ=" },
        .{ "fooba", "MZXW6YTB", "MZXW6YTB" }, .{ "foobar", "MZXW6YTBOI", "MZXW6YTBOI======" }
    } {
        const s = encode(a, x[0]);
        defer mem.free(a, s);
        const p = encode(a, x[0], true);
        defer mem.free(a, p);
        const b = try decode(a, x[2]);
        defer mem.free(a, b);
        try #expect(s == x[1] and p == x[2] and b == x[0]);
    }
    const b = try decode(a, "mzxw 6ytb-oi");
    defer mem.free(a, b);
    try #expect(b == "foobar");
    try #expect_error(error.bad_encoding, decode(a, "MZXW1"));
    try #expect_error(error.bad_encoding, decode(a, "M"));
}
