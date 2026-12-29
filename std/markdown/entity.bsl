// HTML 的 &名字; &#数字; &#x十六进制;。名字照 WHATWG 的表（两千多个，entities.txt：一行一个，按字节排好，名字、空格、字）
import std.core.fmt;
import std.core.mem;
import std.core.text;

const names = #embed_file("entities.txt");

pub const Found = struct { len: usize, text: [8]u8, size: usize };

/// s 从 & 起：是一个写全了的实体时给它的字和它有多长。没有分号的、不认识的不算（Markdown 里就是普通的字）
pub fn at(s: []const u8) ?Found {
    const end = s[0..#min(s.len, 34)].index_of(";") ?? return null;
    const body = s[1..end];
    var f = Found{ .len = end + 1, .text = undefined, .size = 0 };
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
    const got = lookup(body) ?? return null;
    f.size = got.len;
    mem.copy(&f.text, got);
    return f;
}

// 对半找：落在一行中间就退到行首
fn lookup(name: []const u8) ?[]const u8 {
    if (name.len == 0 or !ascii.is_alpha(name[0])) return null;
    var lo: usize = 0;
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

test "有名字的、数字的、不认识的" {
    try #expect(same("&amp;x", "&", 5)
        and same("&copy;", "©", 6)
        and same("&ngE;", "≧̸", 5)
        and same("&zwnj;", "\u{200c}", 6));
    try #expect(same("&#35;", "#", 5)
        and same("&#x1F600;", "😀", 9)
        and same("&#0;", "\u{fffd}", 4)
        and same("&#xD800;", "\u{fffd}", 8));
    try #expect(at("&amp") == null
        and at("&nothing;") == null
        and at("&;") == null
        and at("&#;") == null
        and at("&#x1234567;") == null);
    try #expect(same("&Tab;", "\t", 5)
        and same("&NewLine;", "\n", 9)
        and same("&AElig;", "Æ", 7)
        and same("&zwj;", "\u{200d}", 5));
}

test fn same(s: []const u8, want: []const u8, len: usize) bool {
    const f = at(s) ?? return false;
    return f.len == len and f.text[0..f.size] == want;
}
