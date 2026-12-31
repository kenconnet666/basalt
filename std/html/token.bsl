// 切成一个个标签、一段段字（WHATWG 的 HTML 标准第 13.2.5 节的分词）：怎么写坏了都有个说法，没有“错误”。
// 初稿从 Go 的 golang.org/x/net/html（BSD，见 LICENSE-go）转来，改成整篇在内存里：没有要换的字就指着原文。
import std.core.collections.{List, Set};
import std.core.mem;
import std.core.text.ascii;
import std.core.text.html.{unescape};

pub const Kind = enum { text, start, end, comment, doctype };

pub const Attr = struct { name: []const u8, value: []const u8 = "", space: []const u8 = "" };

pub const Token = struct {
    kind: Kind,
    name: []const u8 = "", // 标签的名字，小写
    data: []const u8 = "", // 字、注释、<!DOCTYPE 后面的
    attrs: []Attr = &.{},
    closed: bool = false, // <br/>：网页的元素上没有意思，svg 里有。<!DOCTYPE 上：写坏了
};

pub const Tokenizer = struct {
    @arena a: mem.Allocator,
    s: []const u8,
    at: usize = 0,
    raw_tag: []const u8 = "", // 后面的字一直到 </它> 都是它的（script、style、textarea……）：造树的看到这样的标签时写上
    cdata: bool = false, // 在 svg、math 里：认 <![CDATA[

    /// 下一个；完了是 null
    pub fn next(self: *Tokenizer) ?Token {
        const s = self.s;
        while (self.raw_tag.len == 0 and s[self.at..].starts_with("</>")) { self.at += 3; } // </> 什么都不是
        const from = self.at;
        if (from >= s.len) return null;
        if (self.raw_tag.len != 0) {
            const tag = self.raw_tag;
            const whole = tag == "plaintext" or tag == "rcdata";
            const to = if (whole) s.len else if (tag == "script") self.script_end() else self.raw_end(from, tag);
            if (!whole) self.raw_tag = "";
            if (to != from) {
                self.at = to;
                return self.words(s[from..to], tag not in .{ "textarea", "title", "rcdata" }, true);
            }
        }
        var i = from;
        while (true) {
            i += s[i..].index_of_byte('<') ?? s.len - i;
            if (i + 1 >= s.len) break;
            const c = s[i + 1];
            if (!(ascii.is_alpha(c) or c in .{ '/', '!', '?' })) { i += 1; continue; }
            if (c == '/' and i + 2 >= s.len) break;
            if (i != from) break; // 前面有字：先给字
            switch (c) {
                '/' => {
                    if (ascii.is_alpha(s[i + 2])) return self.tag(i + 2, .end);
                    return self.bogus(i + 2);
                },
                '!' => return self.declaration(i + 2),
                '?' => return self.bogus(i + 1),
                else => return self.tag(i + 1, .start),
            }
        }
        const to = if (i + 1 >= s.len or i == from) s.len else i;
        self.at = to;
        return self.words(s[from..to], false, false);
    }

    fn words(self: *Tokenizer, s: []const u8, raw: bool, nul: bool) Token {
        var t = lines(self.a, s);
        if (nul) t = no_nul(self.a, t);
        return .{ .kind = .text, .data = if (raw) t else unescape(self.a, t) };
    }

    // 从 from 到 > 为止是一条注释（<?xml …>、</ 3>、<!写错的>）
    fn bogus(self: *Tokenizer, from: usize) Token {
        const to = from + (self.s[from..].index_of_byte('>') ?? self.s.len - from);
        self.at = #min(to + 1, self.s.len);
        return .{ .kind = .comment, .data = no_nul(self.a, lines(self.a, self.s[from..to])) };
    }

    fn declaration(self: *Tokenizer, from: usize) Token {
        const rest = self.s[from..];
        if (rest.starts_with("--")) return self.comment(from + 2);
        if (rest.len >= 7 and ascii.eql_ignore_case(rest[0..7], "doctype")) {
            const n = rest.index_of_byte('>');
            self.at = if (n) |k| from + k + 1 else self.s.len;
            return self.doctype(rest[7 .. n ?? rest.len], n != null);
        }
        if (self.cdata) if (rest.strip_prefix("[CDATA[")) |inner| {
            const n = inner.index_of("]]>") ?? inner.len;
            self.at = #min(from + 7 + n + 3, self.s.len);
            return self.words(inner[0..n], true, false);
        };
        return self.bogus(from);
    }

    // <!DOCTYPE html PUBLIC "…" "…">：closed 是写坏了（照老浏览器排版）
    fn doctype(self: *Tokenizer, s: []const u8, ended: bool) Token {
        const body = lines(self.a, s).trim_start(" \n\t\x0c");
        const cut = body.index_where(is_space) ?? body.len;
        var t = Token{ .kind = .doctype, .name = lower(self.a, body[0..cut]), .closed = !ended or cut == 0 };
        var rest = body[cut..].trim_start(" \n\t\x0c");
        var ids = List(Attr).init(self.a);
        if (rest.len == 0) return t;
        const key = rest[0..#min(6, rest.len)];
        const public = ascii.eql_ignore_case(key, "public");
        if (!public and !ascii.eql_ignore_case(key, "system")) { t.closed = true; return t; }
        rest = rest[6..];
        for name in [_][]const u8{ "public", "system" } {
            if (name == "public" and !public) continue;
            rest = rest.trim_start(" \n\t\x0c");
            if (rest.len == 0 or rest[0] not in .{ '"', '\'' }) { // "system" 前面有 "public" 时可以不写
                if (rest.len != 0 or name == "public" or !public) t.closed = true;
                break;
            }
            const n = rest[1..].index_of_byte(rest[0]) ?? {
                t.closed = true;
                ids.push(.{ .name, .value = no_nul(self.a, rest[1..]) });
                break;
            };
            ids.push(.{ .name, .value = no_nul(self.a, rest[1..][0..n]) });
            rest = rest[n + 2 ..];
            if (name == "system" and rest.trim_start(" \n\t\x0c").len != 0) t.closed = false; // 后面再写什么都不算坏
        }
        t.attrs = ids.items;
        return t;
    }

    // <!-- 后面：-->、--!> 收尾，<!-->、<!---> 是空的，没收尾的到底
    fn comment(self: *Tokenizer, from: usize) Token {
        const s = self.s;
        var i = from;
        var dashes: usize = 0;
        var fresh = true; // 还只有横线
        var to = s.len;
        self.at = s.len;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '-') { dashes += 1; continue; }
            if (c == '>' and (dashes >= 2 or fresh)) {
                to = i -| 2;
                self.at = i + 1;
                break;
            }
            if (c == '!' and dashes >= 2 and i + 1 < s.len) {
                if (s[i + 1] == '>') { to = i - 2; self.at = i + 2; break; }
                if (s[i + 1] == '-') { i += 1; dashes = 1; fresh = false; continue; }
            }
            dashes = 0;
            fresh = false;
        }
        if (i >= s.len) for tail in [_][]const u8{ "--!", "--", "-" } { // 没收尾：末尾的横线不算
            if (s[from..].ends_with(tail)) { to = s.len - tail.len; break; }
        }
        return .{ .kind = .comment, .data = no_nul(self.a, lines(self.a, s[from..#max(from, to)])) };
    }

    // 标签：名字、属性（重名的只要头一个）。写到一半没了的整个不要
    fn tag(self: *Tokenizer, from: usize, kind: Kind) ?Token {
        const s = self.s;
        var i = from;
        while (i < s.len and !(is_space(s[i]) or s[i] in .{ '/', '>' })) { i += 1; }
        const name = lower(self.a, s[from..i]);
        var attrs = List(Attr).init(self.a);
        var many = Set([]const u8){}; // 属性多了才用
        var last_end: usize = 0; // 最后一个属性值到哪：<a b=c/> 的 / 是值里的
        while (true) {
            i = skip_space(s, i);
            if (i >= s.len) { self.at = s.len; return null; }
            if (s[i] == '>') break;
            const key = i;
            while (i < s.len and !(is_space(s[i]) or s[i] in .{ '/', '>' } or (s[i] == '=' and i != key))) { i += 1; }
            const key_end = i;
            i = skip_space(s, i);
            var value: []const u8 = "";
            if (i < s.len and s[i] == '/') i += 1
            else if (i < s.len and s[i] == '=') {
                i = skip_space(s, i + 1);
                if (i >= s.len) { self.at = s.len; return null; }
                if (s[i] in .{ '"', '\'' }) {
                    const n = s[i + 1 ..].index_of_byte(s[i]) ?? { self.at = s.len; return null; };
                    value = s[i + 1 ..][0..n];
                    i += n + 2;
                } else {
                    const v = i;
                    while (i < s.len and !(is_space(s[i]) or s[i] == '>')) { i += 1; }
                    value = s[v..i];
                    last_end = i;
                }
            }
            if (key == key_end or kind == .end) continue;
            const k = lower(self.a, s[key..key_end]);
            if (attrs.items.len < 16) { if (attrs.items.any(|x| => x.name == k)) continue; } else {
                if (many.len() == 0) for x in attrs.items { many.put(self.a, x.name); }
                if (!many.put(self.a, k)) continue;
            }
            attrs.push(.{ .name = k, .value = unescape(self.a, no_nul(self.a, lines(self.a, value)), true) });
        }
        self.at = i + 1;
        const closed = kind == .start and s[i - 1] == '/' and last_end != i;
        return .{ .kind, .name, .attrs = attrs.items, .closed };
    }

    // 从 from 起第一个 </tag 在哪（后面得是空白、/、>）；没有就到底
    fn raw_end(self: *const Tokenizer, from: usize, tag_name: []const u8) usize {
        var i = from;
        while (true) {
            i += self.s[i..].index_of("</") ?? return self.s.len;
            if (self.ends(i, tag_name)) return i;
            i += 2;
        }
    }

    // i 处是 </tag 加一个收尾的字
    fn ends(self: *const Tokenizer, i: usize, tag_name: []const u8) bool {
        const rest = self.s[i..];
        return rest.starts_with("</") and named(rest[2..], tag_name);
    }

    // <script> 里面到哪完：里头有 <!-- 的话，再写一对 <script>…</script> 不算数（老网页的写法，标准照着来）
    fn script_end(self: *const Tokenizer) usize {
        const s = self.s;
        var i = self.at;
        var mode: enum { plain, escaped, twice } = .plain;
        var dashes: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == '<') {
                const rest = s[i..];
                if (mode == .plain and rest.starts_with("<!--")) { mode = .escaped; dashes = 2; i += 4; continue; }
                if (mode != .twice and self.ends(i, "script")) return i;
                if (mode == .twice and self.ends(i, "script")) {
                    mode = .escaped;
                    dashes = 0;
                    i += "</script".len + 1;
                    continue;
                }
                if (mode == .escaped and named(rest[1..], "script")) {
                    mode = .twice;
                    dashes = 0;
                    i += "<script".len + 1;
                    continue;
                }
            }
            if (c == '>' and mode != .plain and dashes >= 2) mode = .plain;
            dashes = if (c == '-') dashes + 1 else 0;
            i += 1;
        }
        return s.len;
    }
};

fn named(s: []const u8, tag_name: []const u8) bool {
    return s.len > tag_name.len and ascii.eql_ignore_case(s[0..tag_name.len], tag_name)
        and (is_space(s[tag_name.len]) or s[tag_name.len] in .{ '/', '>' });
}

pub fn is_space(c: u8) bool { return c in .{ ' ', '\n', '\r', '\t', '\x0c' }; }

fn skip_space(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and is_space(s[i])) { i += 1; }
    return i;
}

fn lower(@arena a: mem.Allocator, s: []const u8) []const u8 {
    const t = no_nul(a, s);
    for c in t { if (ascii.is_upper(c)) return t.to_lower_ascii(a); }
    return t;
}

// 换行都是 \n
fn lines(@arena a: mem.Allocator, s: []const u8) []const u8 {
    if (s.index_of_byte('\r') == null) return s;
    var out = List(u8).init_capacity(a, s.len);
    for c, i in s, [0..) {
        if (c == '\r' and i + 1 < s.len and s[i + 1] == '\n') continue;
        out.push(if (c == '\r') '\n' else c);
    }
    return out.items;
}

fn no_nul(@arena a: mem.Allocator, s: []const u8) []const u8 {
    return if (s.index_of_byte(0) == null) s else s.replace(a, "\0", "\u{fffd}");
}
