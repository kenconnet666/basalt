//*
字节相关的类型：Uuid。十六进制编解码在 std.core.hex，字节序读写在 std.core.mem（mem.read / mem.write、mem.int_at），
一样一样地读写二进制是 std.core.io 的 BytesReader / BytesWriter。

UUID（RFC 9562）：16 个字节，文本是 8-4-4-4-12 的小写十六进制（550e8400-e29b-41d4-a716-446655440000）。
v4 是随机的；v7 前 48 位是毫秒的 Unix 时间、后面随机，按时间大致有序，做主键对 B 树索引友好。
std.core 不碰系统，所以 v4 / v7 吃调用方给的随机字节（`std.crypto.uuid_v4()` / `uuid_v7(unix_ms)` 用系统的密码学安全随机数帮你填）。
parse 认带横线的 36 个字符、不带横线的 32 个字符（大小写都认）。插值里写 $"{id}" 得到带横线的小写。
    const id = crypto.uuid_v7(unix_ms);
    const back = try Uuid.parse("550e8400-e29b-41d4-a716-446655440000");
*//

import std.core.io;
import std.core.mem;
import .text.hex;

@derive(.eq)
pub const Uuid = struct {
    bytes: [16]u8,

    pub const nil = Uuid{ .bytes = #zero([16]u8) };

    /// rand：16 个随机字节（版本和变体位会被覆盖）
    pub fn v4(rand: [16]u8) Uuid {
        var u = Uuid{ .bytes = rand };
        u.bytes[6] = (u.bytes[6] & 0x0f) | 0x40;
        u.bytes[8] = (u.bytes[8] & 0x3f) | 0x80;
        return u;
    }

    /// unix_ms：现在的 Unix 毫秒；rand：随机字节（前 6 个被时间盖掉）
    pub fn v7(unix_ms: u64, rand: [16]u8) Uuid {
        var u = Uuid{ .bytes = rand };
        var i: usize = 0;
        while (i < 6) {
            u.bytes[i] = ((unix_ms >> (((5 - i) * 8) as u6)) & 0xff) as u8;
            i += 1;
        }
        u.bytes[6] = (u.bytes[6] & 0x0f) | 0x70;
        u.bytes[8] = (u.bytes[8] & 0x3f) | 0x80;
        return u;
    }

    /// 单调的 v7（RFC 9562 第 6.2 节的方法 2）：时间往前走了就是新的 v7；没走（同一毫秒、时钟回拨）就沿用 prev 的毫秒，
    /// 后面 74 位随机位当计数加 1（溢出时毫秒进 1）——连续生成的严格递增。prev 是 nil 时同 v7
    pub fn v7_after(prev: Uuid, unix_ms: u64, rand: [16]u8) Uuid {
        const prev_ms = prev.unix_ms();
        if (prev.is_nil() or unix_ms > prev_ms) return Uuid.v7(unix_ms, rand);
        const b = prev.bytes;
        var c: u128 = ((b[6] & 0x0f) as u128) << 70 | (b[7] as u128) << 62 | ((b[8] & 0x3f) as u128) << 56;
        for i in [9..16) {
            c |= (b[i] as u128) << (((15 - i) * 8) as u7);
        }
        c += 1;
        var ms = prev_ms;
        if (c >> 74 != 0) { // 这一毫秒的计数用完了：借下一毫秒
            ms += 1;
            c = 0;
        }
        var u = Uuid.v7(ms, rand);
        u.bytes[6] = 0x70 | ((c >> 70) & 0x0f) as u8;
        u.bytes[7] = ((c >> 62) & 0xff) as u8;
        u.bytes[8] = 0x80 | ((c >> 56) & 0x3f) as u8;
        for i in [9..16) {
            u.bytes[i] = ((c >> (((15 - i) * 8) as u7)) & 0xff) as u8;
        }
        return u;
    }

    /// v7 的前 48 位：Unix 毫秒
    pub fn unix_ms(self: Uuid) u64 {
        var ms: u64 = 0;
        for i in [0..6) {
            ms = (ms << 8) | self.bytes[i] as u64;
        }
        return ms;
    }

    pub fn version(self: Uuid) u8 {
        return self.bytes[6] >> 4;
    }

    pub fn is_nil(self: Uuid) bool {
        return self.bytes[0..] == Uuid.nil.bytes[0..];
    }

    pub fn eq(self: Uuid, o: Uuid) bool {
        return self.bytes[0..] == o.bytes[0..];
    }

    pub fn parse(s: []const u8) !Uuid {
        var u = Uuid{ .bytes = undefined };
        var digits: [32]u8 = undefined;
        if (s.len == 36) {
            if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return error.syntax;
            var n: usize = 0;
            for c, i in s, [0..) {
                if (i == 8 or i == 13 or i == 18 or i == 23) continue;
                digits[n] = c;
                n += 1;
            }
        } else if (s.len == 32) {
            for c, i in s, [0..) {
                digits[i] = c;
            }
        } else {
            return error.syntax;
        }
        const n = hex.decode(&u.bytes, digits[0..]) catch return error.syntax;
        return if (n == 16) u else error.syntax; // hex 认的空白、横线不算位
    }

    /// 带横线的小写文本，写进 buf（36 字节）
    pub fn text(self: Uuid, buf: *[36]u8) []const u8 {
        var h: [32]u8 = undefined;
        _ = hex.encode(&h, &self.bytes);
        var n: usize = 0;
        for c, i in h, [0..) {
            if (i == 8 or i == 12 or i == 16 or i == 20) {
                buf[n] = '-';
                n += 1;
            }
            buf[n] = c;
            n += 1;
        }
        return buf[0..36];
    }

    pub fn format(self: Uuid, w: io.Writer) !void {
        var buf: [36]u8 = undefined;
        try w.write(self.text(&buf));
    }
};

fn fails(r: $R) bool {
    _ = r catch return true;
    return false;
}

test "UUID：文本往返、版本位、v7 按时间有序" {
    const u = try Uuid.parse("550e8400-e29b-41d4-a716-446655440000");
    var buf: [36]u8 = undefined;
    try #expect(u.text(&buf) == "550e8400-e29b-41d4-a716-446655440000");
    try #expect(u.version() == 4);
    const v = try Uuid.parse("550E8400E29B41D4A716446655440000"); // 不带横线、大写
    try #expect(u.eq(v));
    try #expect(fails(Uuid.parse("550e8400-e29b-41d4-a716-44665544000")));
    try #expect(fails(Uuid.parse("550e8400_e29b-41d4-a716-446655440000")));
    try #expect(Uuid.nil.is_nil() and !u.is_nil());
    var ones: [16]u8 = undefined;
    for i in [0..16) {
        ones[i] = 0xff;
    }
    const a = Uuid.v4(ones);
    try #expect(a.version() == 4 and (a.bytes[8] >> 6) == 2);
    const x = Uuid.v7(1_700_000_000_000, ones);
    const y = Uuid.v7(1_700_000_000_001, ones);
    try #expect(x.version() == 7 and mem.less(x.bytes[0..6], y.bytes[0..6]));
}

test "UUID：单调的 v7——同一毫秒、时钟回拨也严格递增，版本和变体位不变，计数用完借下一毫秒" {
    var zeros: [16]u8 = undefined;
    for i in [0..16) {
        zeros[i] = 0;
    }
    var prev = Uuid.nil;
    var i: usize = 0;
    while (i < 1000) {
        const ms: u64 = if (i < 500) 1_700_000_000_000 else 1_699_999_999_000; // 后半截时钟往回拨了
        const next = Uuid.v7_after(prev, ms, zeros);
        try #expect(next.version() == 7 and (next.bytes[8] >> 6) == 2);
        if (!prev.is_nil()) try #expect(mem.less(prev.bytes[0..], next.bytes[0..]));
        prev = next;
        i += 1;
    }
    try #expect(prev.unix_ms() == 1_700_000_000_000);
    var full = Uuid.v7(5, zeros); // 74 位计数全是 1：再加 1 就借下一毫秒
    full.bytes[6] |= 0x0f;
    full.bytes[7] = 0xff;
    full.bytes[8] |= 0x3f;
    for k in [9..16) {
        full.bytes[k] = 0xff;
    }
    const after = Uuid.v7_after(full, 5, zeros);
    try #expect(after.unix_ms() == 6 and after.version() == 7 and mem.less(full.bytes[0..], after.bytes[0..]));
}
