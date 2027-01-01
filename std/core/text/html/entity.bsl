// HTML 的 &名字; &#数字; &#x十六进制;。名字照 WHATWG 的表（两千多个，entities.txt：一行一个，按字节排好，名字、空格、字）
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.text;

const names = #embed_file("entities.txt");

pub const Entity = struct { len: usize, text: [8]u8, size: usize };

/// s 从 & 起：是一个写全了的实体时给它的字和它有多长。没有分号的、不认识的不算（Markdown 里就是普通的字）
pub fn entity_at(s: []const u8) ?Entity {
    const end = s[0..#min(s.len, 34)].index_of(";") ?? return null;
    const body = s[1..end];
    var f = Entity{ .len = end + 1, .text = undefined, .size = 0 };
    if (body.strip_prefix("#")) |n| {
        const hex = n.starts_with("x") or n.starts_with("X");
        const digits = if (hex) n[1..] else n;
        if (digits.len == 0 or digits.len > (if (hex) 6 else 7)) return null;
        if (!digits.all(|c| => if (hex) ascii.is_hex(c) else ascii.is_digit(c))) return null;
        const cp = fmt.parse_int(u32, digits, if (hex) 16 else 10) catch return null;
        const ok = cp != 0 and cp <= 0x10ffff and (cp < 0xd800 or cp > 0xdfff);
        var one: [4]u8 = undefined;
        f.size = text.encode(if (ok) cp else 0xfffd, &one);
        mem.copy(&f.text, &one);
        return f;
    }
    const got = entity(body) ?? return null;
    f.size = got.len;
    mem.copy(&f.text, got);
    return f;
}

/// 网页里的字解开：&amp; → &、&#x4F60; → 你。照浏览器的规矩：老的那一百来个没有分号也认（&copy2026），
/// attribute（属性的值里）时后面跟着字母、数字、= 的不认（?a=1&copy=2 是网址）。没有要换的给原来那段
@also_called("html_unescape", "decode", "unescape_html", "decode_entities", "htmlspecialchars_decode")
pub fn unescape(@arena a: mem.Allocator, s: []const u8, attribute: bool = false) []const u8 {
    var from = s.index_of_byte('&') ?? return s;
    var out = List(u8).init_capacity(a, s.len);
    out.append_slice(s[0..from]);
    while (from < s.len) {
        const f = html_at(s[from..], attribute);
        if (f) |x| { out.append_slice(x.text[0..x.size]); from += x.len; } else { out.push('&'); from += 1; }
        const next = s[from..].index_of_byte('&') ?? s.len - from;
        out.append_slice(s[from..][0..next]);
        from += next;
    }
    return out.items;
}

// s 从 & 起
fn html_at(s: []const u8, attribute: bool) ?Entity {
    if (s.len < 2) return null;
    if (s[1] == '#') return numbered(s);
    var n: usize = 1;
    while (n < s.len and ascii.is_alnum(s[n])) { n += 1; }
    if (n == 1) return null;
    const ended = n < s.len and s[n] == ';';
    if (ended) if (entity(s[1..n])) |got| return found(got, n + 1);
    if (attribute) { // 只认整个都是名字、后面不是 = 的
        if (ended or !is_loose(s[1..n]) or (n < s.len and s[n] == '='))
            return if (ended and is_loose(s[1..n])) found(entity(s[1..n]).!, n) else null;
        return found(entity(s[1..n]).!, n);
    }
    var k = #min(n, 7); // 最长的六个字母
    while (k > 2) : (k -= 1) { if (is_loose(s[1..k])) return found(entity(s[1..k]).!, k); }
    return null;
}

fn found(got: []const u8, len: usize) Entity {
    var f = Entity{ .len, .text = undefined, .size = got.len };
    mem.copy(&f.text, got);
    return f;
}

fn numbered(s: []const u8) ?Entity {
    const hex = s.len > 2 and s[2] in .{ 'x', 'X' };
    var i: usize = if (hex) 3 else 2;
    const digits = i;
    var cp: u32 = 0;
    while (i < s.len) : (i += 1) {
        const d: u32 = if (ascii.is_digit(s[i])) s[i] - '0'
            else if (hex and ascii.is_hex(s[i])) (s[i] | 0x20) - 'a' + 10
            else break;
        cp = #min(cp * (if (hex) 16 else 10) + d, 0x11_0000); // 再长也不绕回去
    }
    if (i == digits) return null;
    if (i < s.len and s[i] == ';') i += 1;
    if (cp in [0x80..0x9f]) cp = windows_1252[cp - 0x80] as u32; // 写的人想的是 Windows 的码：&#150; 是 –
    if (cp == 0 or cp > 0x10ffff or cp in [0xd800..0xdfff]) cp = 0xfffd;
    var one: [4]u8 = undefined;
    return found(one[0..text.encode(cp, &one)], i);
}

const windows_1252 = [_]u16{
    0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f,
    0x90, 0x2018, 0x2019,
    0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178
};

fn is_loose(name: []const u8) bool {
    if (name.len < 2 or name.len > 6) return false;
    var it = loose.split_whitespace();
    while (it.next()) |x| { if (x == name) return true; }
    return false;
}

// 没有分号也认的（HTML 4 就有的那些）
const loose =
    \\ AElig AMP Aacute Acirc Agrave Aring Atilde Auml COPY Ccedil ETH Eacute Ecirc Egrave Euml GT Iacute Icirc
    \\ Igrave Iuml LT Ntilde Oacute Ocirc Ograve Oslash Otilde Ouml QUOT REG THORN Uacute Ucirc Ugrave Uuml Yacute
    \\ aacute acirc acute aelig agrave amp aring atilde auml brvbar ccedil cedil cent copy curren deg divide eacute
    \\ ecirc egrave eth euml frac12 frac14 frac34 gt iacute icirc iexcl igrave iquest iuml laquo lt macr micro
    \\ middot nbsp not ntilde oacute ocirc ograve ordf ordm oslash otilde ouml para plusmn pound quot raquo reg
    \\ sect shy sup1 sup2 sup3 szlig thorn times uacute ucirc ugrave uml uuml yacute yen yuml
;

/// 叫 name 的实体是什么字：entity("nbsp")、entity("hellip")；不认识的是 null。读 XHTML、EPUB 时交给 xml.parse：.{ .entity = html.entity }
@also_called("entity_text", "named_entity", "entity_name", "lookup_entity")
pub fn entity(name: []const u8) ?[]const u8 {
    if (name.len == 0 or !ascii.is_alpha(name[0])) return null;
    var lo: usize = 0; // 对半找：落在一行中间就退到行首
    var hi: usize = names.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const from = if (names[0..mid].last_index_of("\n")) |i| i + 1 else 0;
        const line = names[from .. from + names[from..].index_of("\n").!];
        const cut = line.index_of(" ").!;
        const order = line[0..cut].compare(name);
        if (order == 0) return if (line[cut + 1 ..] == "\\n") "\n" else line[cut + 1 ..];
        if (order < 0) lo = from + line.len + 1 else hi = from;
    }
    return null;
}

import std.core.text.ascii;
import std.core.testing;

test "有名字的、数字的、不认识的" {
    try #expect(same("&amp;x", "&", 5)
        and same("&copy;", "©", 6)
        and same("&ngE;", "≧̸", 5)
        and same("&zwnj;", "\u{200c}", 6));
    try #expect(same("&#35;", "#", 5)
        and same("&#x1F600;", "😀", 9)
        and same("&#0;", "\u{fffd}", 4)
        and same("&#xD800;", "\u{fffd}", 8));
    try #expect(entity_at("&amp") == null
        and entity_at("&nothing;") == null
        and entity_at("&;") == null
        and entity_at("&#;") == null
        and entity_at("&#x1234567;") == null);
    try #expect(same("&Tab;", "\t", 5)
        and same("&NewLine;", "\n", 9)
        and same("&AElig;", "Æ", 7)
        and same("&zwj;", "\u{200d}", 5));
}

test fn same(s: []const u8, want: []const u8, len: usize) bool {
    const f = entity_at(s) ?? return false;
    return f.len == len and f.text[0..f.size] == want;
}

test "网页里的：没有分号的、属性里的网址、Windows 的码" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for x in [_][2][]const u8{
        .{ "a &lt;b&gt; &amp;&amp; c", "a <b> && c" },
        .{ "&copy2026 &notit; &notin; &noti;", "©2026 ¬it; ∉ ¬i;" },
        .{ "&#20320;&#x597D &#150; &#0; &#x110000;", "你好 – \u{fffd} \u{fffd}" },
        .{ "&; & &# &#x; &zzz; &nothing;", "&; & &# &#x; &zzz; ¬hing;" }, .{ "&acE;", "∾̳" }
    } { try #expect(unescape(a, x[0]) == x[1]); }
    try #expect(unescape(a, "?a=1&copy=2&lt;3&ampx", true) == "?a=1&copy=2<3&ampx"
        and unescape(a, "&copy", true) == "©");
}
