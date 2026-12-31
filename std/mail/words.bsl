// 信里的几种写法：头里的 =?gbk?B?…?=（RFC 2047）、quoted-printable（RFC 2045）、参数里的 name*0*=UTF-8''…（RFC 2231）
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.text;
import std.core.text.ascii;
import std.core.text.charset.{Charset, decode, to_utf8};

/// 头的值转成 UTF-8：=?…?= 解开（挨着的两个中间的空白不算），没写编码的字节照内容猜
pub fn decode_words(a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init(a);
    var bytes = List(u8).init(a); // 一种编码的攒着一起转：有人把一个汉字切在两个 =?…?= 里
    defer bytes.deinit();
    var from: ?Charset = null;
    var rest = s;
    while (rest.len != 0) {
        const at = rest.index_of("=?") ?? rest.len;
        if (at < rest.len) if (one_word(a, rest[at..])) |w| {
            defer mem.free(a, w.data);
            if (from == null or !blank(rest[0..at])) {
                flush(a, &out, &bytes, from);
                plain(a, &out, rest[0..at]);
            } else if (from != w.charset or w.charset == .iso_2022_jp) flush(a, &out, &bytes, from); // 日文的那种每截自己换回 ASCII
            from = w.charset;
            bytes.append_slice(w.data);
            rest = rest[at + w.len ..];
            continue;
        }
        const to = if (at < rest.len) at + 2 else at; // 不是 =?…?=：照原样
        if (from != null) { flush(a, &out, &bytes, from); from = null; }
        // 后面还有 =? 的话先只走到它前面
        plain(a, &out, rest[0..to]);
        rest = rest[to..];
    }
    flush(a, &out, &bytes, from);
    return out.to_owned_slice();
}

fn flush(a: mem.Allocator, out: *List(u8), bytes: *List(u8), from: ?Charset) void {
    if (bytes.items.len == 0) return;
    const s = decode(a, bytes.items, from ?? .utf_8);
    defer mem.free(a, s);
    out.append_slice(s);
    bytes.clear();
}

fn plain(a: mem.Allocator, out: *List(u8), s: []const u8) void {
    if (text.first_invalid(s) == null) return out.append_slice(s);
    const t = to_utf8(a, s);
    defer mem.free(a, t);
    out.append_slice(t);
}

fn blank(s: []const u8) bool { return s.trim().len == 0; }

const Word = struct { charset: Charset, data: []u8, len: usize };

// s 以 =? 开头；不是一个完整的 =?编码?B|Q?字?= 就是 null
fn one_word(a: mem.Allocator, s: []const u8) ?Word {
    const .{ .head = name, .tail = after } = s[2..].split_once("?") ?? return null;
    if (after.len < 2 or after[1] != '?') return null;
    const body = after[2..];
    const end = body.index_of("?=") ?? return null;
    const coded = body[0..end];
    const cs = Charset.from_name(name.before("*")) ?? return null; // =?UTF-8*zh?…：后面是哪种语言
    const data = switch (ascii.to_lower(after[0])) {
        'b' => from_base64(a, coded),
        'q' => from_quoted(a, coded, true),
        else => return null
    };
    return .{ .charset = cs, .data, .len = 2 + name.len + 3 + end + 2 };
}

/// base64，不是字母表里的都跳过、末尾缺了 = 也行：信里断行、混进杂字的都有（std.core.base64 对这些是错误）
pub fn from_base64(a: mem.Allocator, s: []const u8) []u8 {
    var out = List(u8).init_capacity(a, s.len / 4 * 3 + 3);
    var held: u32 = 0;
    var n: u32 = 0; // 攒着几个
    for c in s {
        const v = sixty_four[c];
        if (v == 0xff) continue;
        held = held << 6 | v as u32;
        n += 1;
        if (n != 4) continue;
        out.append_slice(&.{ (held >> 16) as u8, (held >> 8 & 0xff) as u8, (held & 0xff) as u8 });
        held = 0;
        n = 0;
    }
    if (n == 2) out.push((held >> 4) as u8);
    if (n == 3) out.append_slice(&.{ (held >> 10) as u8, (held >> 2 & 0xff) as u8 });
    return out.to_owned_slice();
}

// 字母 → 它是几；0xff 不是字母表里的
const sixty_four = comptime values();

fn values() [256]u8 {
    var t = #splat([256]u8, 0xff);
    for c, i in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/", [0..) { t[c] = i as u8; }
    return t;
}

/// quoted-printable；header：头里的写法，_ 是空格
pub fn from_quoted(a: mem.Allocator, s: []const u8, header: bool = false) []u8 {
    var out = List(u8).init(a);
    var sure: usize = 0; // 到这里为止是真的；后面直接写着的空白要是在行尾，就是路上加的（真的行尾空白写成 =20）
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        if (c in .{ ' ', '\t' }) { out.push(c); continue; }
        if (c in .{ '\r', '\n' }) out.resize(sure, 0);
        if (c != '=') {
            out.push(if (c == '_' and header) ' ' else c);
            sure = out.items.len;
            continue;
        }
        if (i + 1 < s.len) if (hex(s[i])) |h| if (hex(s[i + 1])) |l| {
            out.push(h << 4 | l);
            sure = out.items.len;
            i += 2;
            continue;
        }
        // = 加换行：一行太长折的，接起来
        sure = out.items.len;
        const rest = s[i..].trim_start(" \t");
        if (rest.len == 0) break;
        const end: usize = if (rest.starts_with("\r\n")) 2 else if (rest[0] in .{ '\r', '\n' }) 1 else 0;
        if (end != 0) { i = s.len - rest.len + end; continue; }
        out.push('=');
        sure = out.items.len;
    }
    return out.to_owned_slice();
}

fn hex(c: u8) ?u8 {
    return if (c in ['0'..'9']) c - '0'
        else if (c in ['A'..'F']) c - 'A' + 10
        else if (c in ['a'..'f']) c - 'a' + 10
        else null;
}

/// 头的值里叫 key 的参数（Content-Type 的 charset、boundary、name），转成 UTF-8；没有是 null。
/// 切成几段的（name*0=…; name*1=…）接起来，name*=GBK''%C4%E3 照它说的编码解
pub fn param(a: mem.Allocator, value: []const u8, key: []const u8) ?[]const u8 {
    var bytes = List(u8).init(a);
    defer bytes.deinit();
    var from: ?Charset = null;
    var simple: ?[]const u8 = null;
    defer if (simple) |x| mem.free(a, x);
    var next: u32 = 0; // 等着第几段
    var it = Params{ .s = value };
    while (it.next(a)) |p| {
        defer mem.free(a, p.value);
        if (p.key.len < key.len or !ascii.eql_ignore_case(p.key[0..key.len], key)) continue;
        var tail = p.key[key.len..];
        if (tail.len == 0) {
            if (simple == null) simple = mem.dupe(a, u8, p.value);
            continue;
        }
        if (tail[0] != '*') continue;
        const coded = tail.ends_with("*");
        tail = if (coded and tail.len > 1) tail[1..^1] else tail[1..];
        if (tail.len != 0) {
            const n = fmt.parse_int(u32, tail) catch continue;
            if (n != next) continue;
        } else if (next != 0) continue;
        next += 1;
        var v: []const u8 = p.value;
        if (!coded) { bytes.append_slice(v); continue; }
        if (next == 1) if (v.split_once("'")) |x| if (x.tail.split_once("'")) |y| {
            from = Charset.from_name(x.head);
            v = y.tail;
        }
        var i: usize = 0;
        while (i < v.len) {
            if (v[i] == '%' and i + 2 < v.len) if (hex(v[i + 1])) |h| if (hex(v[i + 2])) |l| {
                bytes.push(h << 4 | l);
                i += 3;
                continue;
            }
            bytes.push(v[i]);
            i += 1;
        }
    }
    if (next != 0) return if (from) |cs| decode(a, bytes.items, cs) else to_utf8(a, bytes.items);
    return decode_words(a, simple ?? return null); // 规矩不许在参数里写 =?…?=，可是都这么写
}

const Param = struct { key: []const u8, value: []u8 };

// 一个个参数："text/plain; charset=utf-8; name=\"a;b.txt\""，头一截（text/plain）跳过
const Params = struct {
    s: []const u8,
    at: usize = 0,

    fn next(self: *Params, a: mem.Allocator) ?Param {
        const s = self.s;
        while (true) {
            var quoted = false;
            while (self.at < s.len and (quoted or s[self.at] != ';')) {
                if (s[self.at] == '"') quoted = !quoted;
                self.at += 1;
            }
            if (self.at >= s.len) return null;
            self.at += 1;
            const from = self.at;
            while (self.at < s.len and s[self.at] not in .{ '=', ';' }) { self.at += 1; }
            if (self.at >= s.len or s[self.at] == ';') continue; // 没有等号的
            const key = s[from..self.at].trim();
            self.at += 1;
            while (self.at < s.len and s[self.at] in .{ ' ', '\t', '\r', '\n' }) { self.at += 1; }
            var out = List(u8).init(a);
            if (self.at < s.len and s[self.at] == '"') {
                self.at += 1;
                while (self.at < s.len and s[self.at] != '"') {
                    if (s[self.at] == '\\' and self.at + 1 < s.len) self.at += 1;
                    out.push(s[self.at]);
                    self.at += 1;
                }
                self.at += 1;
            } else {
                const v = self.at;
                while (self.at < s.len and s[self.at] != ';') { self.at += 1; }
                out.append_slice(s[v..self.at].trim());
            }
            return .{ .key, .value = out.to_owned_slice() };
        }
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "=?…?=：两种写法、挨着的接起来、切开一个汉字的、不完整的照原样" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for x in [_][2][]const u8{
        .{ "=?UTF-8?B?5L2g5aW9?= =?utf-8?q?_=E4=B8=96=E7=95=8C?= ok", "你好 世界 ok" },
        .{ "Re: =?gb2312?B?u+HS6Q==?=", "Re: 会议" },
        .{ "=?gbk?B?xOO6?= =?gbk?B?ww==?=", "你好" }, // “好”切在两截里
        .{ "=?ISO-2022-JP?B?GyRCRnxLXBsoQg==?= =?ISO-2022-JP?B?GyRCOGwbKEI=?=", "日本語" },
        .{ "=?utf-8*zh?Q?a=5Fb?= c", "a_b c" },
        .{ "=?klingon?B?eA==?= =?utf-8?x?y?= =?", "=?klingon?B?eA==?= =?utf-8?x?y?= =?" },
        .{ "a =?utf-8?Q?b?= c =?utf-8?Q?d?=e", "a b c de" },
        .{ "\xc4\xe3\xba\xc3\xca\xc0\xbd\xe7", "你好世界" }, // 直接写了 GBK 的字节
        .{ "", "" },
    } { try #expect(decode_words(a, x[0]) == x[1]); }
}

test "参数：引号、切成几段、带编码的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct { s: []const u8, key: []const u8, want: ?[]const u8 };
    for t in [_]T{
        .{ .s = "text/plain; charset=\"utf-8\"; x=1", .key = "CHARSET", .want = "utf-8" },
        .{ .s = "a/b; name=\"a;b \\\"c\\\".txt\"", .key = "name", .want = "a;b \"c\".txt" },
        .{ .s = "attachment; filename*=GBK''%C4%E3%BA%C3.txt; filename=x", .key = "filename", .want = "你好.txt" },
        .{
            .s = "attachment; filename*0*=UTF-8''%E4%BD; filename*1*=%A0%E5%A5%BD; filename*2=\".txt\"",
            .key = "filename",
            .want = "你好.txt"
        },
        .{ .s = "attachment; filename=\"=?utf-8?B?5L2g5aW9?=.txt\"", .key = "filename", .want = "你好.txt" },
        .{ .s = "text/plain; nothing; charset", .key = "charset", .want = null },
        .{ .s = "text/plain", .key = "charset", .want = null },
    } {
        const got = param(a, t.s, t.key);
        try #expect((got == null) == (t.want == null) and (got ?? "") == (t.want ?? ""));
    }
}

test "base64、quoted-printable：断行、缺 =、折的行、行尾的空白" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(from_base64(a, "aGVs\r\nbG8!") == "hello"
        and from_base64(a, "aGk") == "hi"
        and from_base64(a, "a").len == 0);
    try #expect(from_quoted(a, "a=3Db=\r\nc  \r\nd=zz =") == "a=bc\r\nd=zz ");
    try #expect(from_quoted(a, "a=20\n =\nb \t\nc =20 ") == "a \n b\nc   "); // 写成 =20 的留着，= 前面的也留着
}
