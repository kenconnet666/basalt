//*
十六进制：字节 ↔ 文本（小写）。`encode(buf, data)` 写进调用方给的缓冲（要 data.len * 2 个字节），`decode(buf, s)` 反过来（大小写都认，奇数长度或非十六进制字符是 error.syntax）。
*//

const digits = "0123456789abcdef";

pub fn encode(buf: []u8, data: []const u8) []u8 {
    for b, i in data, [0..) {
        buf[i * 2] = digits[b >> 4];
        buf[i * 2 + 1] = digits[b & 15];
    }
    return buf[0 .. data.len * 2];
}

pub fn value(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

pub fn decode(buf: []u8, s: []const u8) ![]u8 {
    if (s.len % 2 != 0) return error.syntax;
    var i: usize = 0;
    while (i < s.len) {
        const hi = value(s[i]) ?? return error.syntax;
        const lo = value(s[i + 1]) ?? return error.syntax;
        buf[i / 2] = (hi << 4) | lo;
        i += 2;
    }
    return buf[0 .. s.len / 2];
}

fn fails(r: $R) bool {
    _ = r catch return true;
    return false;
}

test "十六进制：编码、解码（大小写都认）、错误" {
    var out: [8]u8 = undefined;
    const data = [_]u8{ 0x00, 0xab, 0xff, 0x10 };
    try #expect(encode(&out, &data) == "00abff10");
    var back: [4]u8 = undefined;
    const d = try decode(&back, "00ABff10");
    try #expect(d.len == 4 and d[1] == 0xab and d[2] == 0xff);
    try #expect(fails(decode(&back, "abc")));
    try #expect(fails(decode(&back, "zz")));
}
