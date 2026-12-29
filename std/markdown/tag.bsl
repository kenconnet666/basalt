// 夹在 Markdown 里的 HTML：哪几种开头是一整块、到哪里为止（CommonMark 第 4.6 节），行内的一个标签有多长（第 6.6 节）
import std.core.text.ascii;

const raw = [_][]const u8{ "script", "pre", "textarea", "style" }; // 里面原样到收尾的标签
const blocks = [_][]const u8{
    "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption", "center", "col", "colgroup",
    "dd",
    "details", "dialog", "dir", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "frame",
    "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "iframe", "legend", "li", "link",
    "main", "menu", "menuitem", "nav", "noframes", "ol", "optgroup", "option", "p", "param", "search", "section",
    "summary", "table", "tbody", "td", "tfoot", "th", "thead", "title", "tr", "track", "ul"
};

/// 这一行（从 < 起）是哪一种 HTML 块的开头：1～7；不是是 null
pub fn starts_block(s: []const u8) ?u8 {
    if (s.starts_with("<!--")) return 2;
    if (s.starts_with("<?")) return 3;
    if (s.starts_with("<![CDATA[")) return 5;
    if (s.len > 2 and s[1] == '!' and ascii.is_alpha(s[2])) return 4;
    const close = s.starts_with("</");
    const name = name_of(s[(if (close) 2 else 1)..]);
    const after = s[(if (close) 2 else 1) as usize + name.len ..];
    const ends = after.len == 0 or after[0] == '>' or ascii.is_space(after[0]);
    if (!close and ends and is_one_of(name, &raw)) return 1;
    if ((ends or after.starts_with("/>")) and is_one_of(name, &blocks)) return 6;
    const n = (if (close) close_tag(s) else open_tag(s)) ?? return null;
    return if (s[n..].trim().len == 0) 7 else null;
}

/// 前五种的块，这一行里有没有收尾
pub fn ends_block(kind: u8, s: []const u8) bool {
    switch (kind) {
        1 => {
            var rest = s;
            while (rest.index_of("</")) |i| {
                rest = rest[i + 2 ..];
                const name = name_of(rest);
                if (rest[name.len..].starts_with(">") and is_one_of(name, &raw)) return true;
            }
            return false;
        },
        2 => return s.contains("-->"),
        3 => return s.contains("?>"),
        4 => return s.contains(">"),
        5 => return s.contains("]]>"),
        else => return false,
    }
}

/// 行内的一个标签、注释、<?…?>、<!…>、CDATA 有多长；不是是 null
pub fn scan(s: []const u8) ?usize {
    if (s.starts_with("<!-->")) return 5;
    if (s.starts_with("<!--->")) return 6;
    if (s.starts_with("<!--")) return upto(s, 4, "-->");
    if (s.starts_with("<?")) return upto(s, 2, "?>");
    if (s.starts_with("<![CDATA[")) return upto(s, 9, "]]>");
    if (s.len > 2 and s[1] == '!' and ascii.is_alpha(s[2])) return upto(s, 2, ">");
    return if (s.starts_with("</")) close_tag(s) else open_tag(s);
}

fn upto(s: []const u8, from: usize, end: []const u8) ?usize {
    return if (s[from..].index_of(end)) |i| from + i + end.len else null;
}

// 标签名：字母开头，后面字母、数字、-
fn name_of(s: []const u8) []const u8 {
    if (s.len == 0 or !ascii.is_alpha(s[0])) return "";
    var n: usize = 1;
    while (n < s.len and (ascii.is_alnum(s[n]) or s[n] == '-')) n += 1;
    return s[0..n];
}

fn is_one_of(name: []const u8, names: []const []const u8) bool {
    return names.any(|x| => ascii.eql_ignore_case(x, name));
}

fn close_tag(s: []const u8) ?usize {
    const name = name_of(s[2..]);
    const i = spaces(s, 2 + name.len);
    return if (name.len != 0 and i < s.len and s[i] == '>') i + 1 else null;
}

fn open_tag(s: []const u8) ?usize {
    const name = name_of(s[1..]);
    if (name.len == 0) return null;
    var i = 1 + name.len;
    while (true) {
        const j = spaces(s, i);
        if (j == s.len) return null;
        if (s[j] == '>') return j + 1;
        if (s[j] == '/') return if (j + 1 < s.len and s[j + 1] == '>') j + 2 else null;
        if (j == i or !(ascii.is_alpha(s[j]) or s[j] in .{ '_', ':' })) return null; // 属性前面要有空白
        i = j + 1;
        while (i < s.len and (ascii.is_alnum(s[i]) or s[i] in .{ '_', '.', ':', '-' })) i += 1;
        const eq = spaces(s, i);
        if (eq == s.len or s[eq] != '=') continue;
        i = spaces(s, eq + 1);
        if (i == s.len) return null;
        if (s[i] in .{ '"', '\'' }) {
            i += 2 + (s[i + 1 ..].index_of_byte(s[i]) ?? return null);
            continue;
        }
        const from = i;
        while (i < s.len and !ascii.is_space(s[i]) and s[i] not in .{ '"', '\'', '=', '<', '>', '`' }) i += 1;
        if (i == from) return null;
    }
}

fn spaces(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and ascii.is_space(s[i])) i += 1;
    return i;
}
