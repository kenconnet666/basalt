// 地址（"张三 <zhang@example.com>, li@example.com"）和日期（"Thu, 31 Dec 2026 09:30:00 +0800"），RFC 5322
import std.core.collections.{List};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text.ascii;
import std.core.time.{Date, DateTime};
import .words.{decode_words};

pub const Address = struct {
    name: []const u8 = "", // 没写是空的
    email: []const u8,

    /// 一个地址："张三 <zhang@example.com>"、"zhang@example.com"；看不懂是 null。字从 a 分配（区域分配器最省事）
    pub fn parse(@arena a: mem.Allocator, s: []const u8) ?Address {
        const xs = addresses(a, s);
        return if (xs.len == 1 and xs[0].email.contains("@")) xs[0] else null;
    }

    pub fn format(self: Address, w: io.Writer) !void {
        if (self.name.len == 0) return w.write(self.email);
        try w.print($"{self.name} <{self.email}>");
    }
};

/// 一串地址；分组的（"朋友: a@x.com, b@x.com;"）摊平，注释（括号里的）当名字
pub fn addresses(@arena a: mem.Allocator, s: []const u8) []Address {
    var out = List(Address).init(a);
    var name = List(u8).init(a); // <…> 前面的，去了引号
    var raw = List(u8).init(a); // 同上，引号留着：没有 <…> 时它就是地址
    var note = List(u8).init(a);
    var email: ?[]const u8 = null;
    var i: usize = 0;
    while (i <= s.len) {
        const c = if (i < s.len) s[i] else ',';
        i += 1;
        switch (c) {
            '"' => {
                raw.push(c);
                while (i < s.len and s[i] != '"') {
                    raw.push(s[i]);
                    if (s[i] == '\\' and i + 1 < s.len) { i += 1; raw.push(s[i]); }
                    name.push(s[i]);
                    i += 1;
                }
                i += 1;
                raw.push(c);
            },
            '(' => {
                var deep: u32 = 1;
                while (i < s.len) {
                    if (s[i] == '\\' and i + 1 < s.len) { note.push(s[i + 1]); i += 2; continue; }
                    if (s[i] == '(') deep += 1;
                    if (s[i] == ')') deep -= 1;
                    if (deep == 0) break;
                    note.push(s[i]);
                    i += 1;
                }
                i += 1;
            },
            '<' => {
                const to = s[i..].index_of_byte('>') ?? s.len - i;
                var x = s[i..][0..to];
                if (x.starts_with("@")) x = x.after(":"); // 老的写法：经哪几台转
                email = packed_of(a, x);
                i += to + 1;
            },
            ':' => { name.clear(); raw.clear(); note.clear(); }, // 分组的名字
            ',', ';' => {
                const words = squeeze(name.items);
                const said = squeeze(note.items);
                if (email) |e| {
                    const shown = decode_words(a, if (words.len != 0) words else said);
                    if (e.len + shown.len != 0) out.push(.{ .email = e, .name = shown }); // 退信的 "MAILER-DAEMON <>" 只有名字
                } else if (raw.items.trim().len != 0)
                    out.push(.{ .email = packed_of(a, raw.items), .name = decode_words(a, said) });
                name.clear();
                raw.clear();
                note.clear();
                email = null;
            },
            '\r', '\n', '\t' => { name.push(' '); raw.push(' '); },
            else => { name.push(c); raw.push(c); },
        }
    }
    return out.to_owned_slice();
}

// 去掉引号外面的空白
fn packed_of(a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init(a);
    var quoted = false;
    for c in s {
        if (c == '"') quoted = !quoted;
        if (quoted or c not in .{ ' ', '\t', '\r', '\n' }) out.push(c);
    }
    return out.to_owned_slice();
}

// 连着的空白并成一个，去掉两头的；就地
fn squeeze(s: []u8) []const u8 {
    var n: usize = 0;
    for c in s {
        const space = c in .{ ' ', '\t', '\r', '\n' };
        if (space and (n == 0 or s[n - 1] == ' ')) continue;
        s[n] = if (space) ' ' else c;
        n += 1;
    }
    return s[0..n].trim();
}

// "+0800" → 比 UTC 早几秒
fn ahead(s: []const u8) ?i32 {
    if (s.len != 5) return null;
    const n = fmt.parse_int(i32, s[1..]) catch return null;
    return (n / 100 * 60 + n % 100) * 60 * (if (s[0] == '-') -1 else 1);
}

const months = "janfebmaraprmayjunjulaugsepoctnovdec";
const zones = [_].{ []const u8, i32 }{
    .{ "est", -5 },
    .{ "edt", -4 },
    .{ "cst", -6 },
    .{ "cdt", -5 },
    .{ "mst", -7 },
    .{ "mdt", -6 },
    .{ "pst", -8 },
    .{ "pdt", -7 }
};

/// 信里的日期；看不懂是 null。星期几、秒、时区可以没有，两位数的年份、EST 这种老写法也认
pub fn parse_date(s: []const u8) ?DateTime {
    var day: ?u8 = null;
    var month: ?u8 = null;
    var year: ?i32 = null;
    var t = DateTime{ .year = 0, .month = 1, .day = 1 };
    var timed = false;
    var it = s.before("(").split_whitespace();
    while (it.next()) |word| {
        const w = word.trim(",");
        if (w.len == 0) continue;
        if (w.contains(":")) {
            const plus = w.index_of_any("+-") ?? w.len; // "09:30+0800" 连着写的
            var k: usize = 0;
            var parts = w[0..plus].split(":");
            while (parts.next()) |p| : (k += 1) {
                const n = fmt.parse_int(u8, p) catch return null;
                switch (k) { 0 => t.hour = n, 1 => t.minute = n, 2 => t.second = n, else => return null }
            }
            timed = true;
            if (t.hour > 23 or t.minute > 59 or t.second > 60) return null;
            t.second = #min(t.second, 59); // 闰秒
            if (plus < w.len) t.offset = ahead(w[plus..]) ?? return null;
        } else if (w[0] in .{ '+', '-' }) {
            t.offset = ahead(w) ?? return null;
        } else if (w[0] in ['0'..'9']) {
            if (day == null and w.len <= 2) { day = fmt.parse_int(u8, w) catch return null; continue; }
            const n = fmt.parse_int(i32, w) catch return null;
            year = if (w.len == 2) n + (if (n < 50) 2000 else 1900) else if (w.len == 3) n + 1900 else n;
        } else if (w.len >= 3) {
            var three: [3]u8 = undefined;
            for *x, c in &three, w[0..3] { x.* = ascii.to_lower(c); }
            if (months.index_of(&three)) |at| if (at % 3 == 0 and month == null) {
                month = (at / 3 + 1) as u8;
                continue;
            }
            if (timed) for z in &zones { if (z.0 == &three) t.offset = z.1 * 3600; }
        }
    }
    t.year = year ?? return null;
    t.month = month ?? return null;
    t.day = day ?? return null;
    return if (Date.exists(t.year, t.month, t.day)) t else null;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "地址：名字、引号、注释、分组、没有名字的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const xs = addresses(
        a,
        "=?utf-8?B?5byg5LiJ?= <zhang@x.com>, \"Last, \\\"F\\\"\" <l@x.com>, j@x.com (John (J.) Doe),\r\n 朋友们: a@x.com, <@r1,@r2:b @x.com>;, \"odd one\"@x.com, MAILER <>,,"
    );
    const want = [_][2][]const u8{
        .{ "张三", "zhang@x.com" }, .{ "Last, \"F\"", "l@x.com" }, .{ "John (J.) Doe", "j@x.com" }, .{ "", "a@x.com" },
        .{ "", "b@x.com" }, .{ "", "\"odd one\"@x.com" }, .{ "MAILER", "" }
    };
    try #expect(xs.len == want.len);
    for x, w in xs, &want { try #expect(x.name == w[0] and x.email == w[1]); }
    try #expect(Address.parse(a, "张三") == null
        and Address.parse(a, "a@x.com, b@x.com") == null
        and Address.parse(a, "") == null);
    const one = Address.parse(a, "张三 <zhang@x.com>").!;
    try #expect(fmt.alloc_print(a, $"{one}") == "张三 <zhang@x.com>");
}

test "日期：规矩的、老写法、看不懂的" {
    const T = struct { s: []const u8, unix: ?i64 };
    for t in [_]T{
        .{ .s = "Thu, 31 Dec 2026 09:30:00 +0800", .unix = 1798680600 },
        .{ .s = "31 Dec 2026 01:30 GMT", .unix = 1798680600 },
        .{ .s = "Wed, 30 Dec 26 20:30:00 EST (Eastern Standard Time)", .unix = 1798680600 },
        .{ .s = "31 Dec 2026 01:30:00+0000", .unix = 1798680600 },
        .{ .s = "Thu Dec 31 09:30:00 2026 +0800", .unix = 1798680600 },
        .{ .s = "30 Feb 2026 00:00:00 +0000", .unix = null },
        .{ .s = "", .unix = null },
        .{ .s = "tomorrow", .unix = null },
        .{ .s = "1 Jan 2026 25:00:00", .unix = null }
    } {
        const got = parse_date(t.s);
        try #expect((if (got) |d| d.to_unix() else -1) == (t.unix ?? -1));
    }
}
