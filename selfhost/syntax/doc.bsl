//*
文档注释：
贴在声明上面的一段注释（一串整行的 //，或者 //* … *// 的块；中间可以隔着属性行，隔了空行就不是）就是它的文档，
文件第一行代码之前最后一段没贴着声明的是模块的说明；正文是 Markdown，第一段是概要，
缩进四格以上、不在列表里的是例子（前面不用空一行）：变成一块 ```basalt 的代码，悬停、文档里照代码显示；
行首的 @param / @return / @error / @example / @see 是块标签（像拼错了的也当标签，检查器报 S108）。
字符串都从给的分配器分配（用 Arena）。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.{LineIndex, edit_distance};
import std.core.collections.{List, RawList};
import .lexer.{block_mark, block_comment_end};
import .ast.{Span, FnDecl};

pub const DocTag = struct {
    tag: []const u8, // param / return / error / example / see / deprecated，别的是拼错了的
    name: []const u8 = "", // @param、@error 的名字
    text: []const u8 = "", // 说明（几行的用 \n 连；@example 是原样的代码）
    span: Span = .{}, // 标签那一行
};

pub const DocComment = struct {
    span: Span = .{},
    summary: []const u8 = "", // 第一段
    body: []const u8 = "", // 后面的段落（Markdown），不含标签
    tags: []DocTag = &.{},

    pub fn param(self: *const DocComment, name: []const u8) ?*const DocTag {
        for *t in self.tags {
            if (t.tag == "param" and t.name == name) return t;
        }
        return null;
    }

    pub fn first(self: *const DocComment, tag: []const u8) ?*const DocTag {
        for *t in self.tags {
            if (t.tag == tag) return t;
        }
        return null;
    }

    // 给悬停、basalt doc：正文，再 Parameters / Returns / Errors / Example / See also
    pub fn markdown(self: *const DocComment, a: mem.Allocator) []u8 {
        var out: RawList(u8) = .{};
        put(a, &out, self.summary);
        if (self.body.len > 0) {
            section(a, &out);
            put(a, &out, self.body);
        }
        self.list(a, &out, "param", "Parameters", "");
        if (self.first("return")) |r| {
            section(a, &out);
            put(a, &out, "**Returns** ");
            put(a, &out, r.text);
        }
        self.list(a, &out, "error", "Errors", "error.");
        for t in self.tags {
            if (!(t.tag == "example")) continue;
            section(a, &out);
            put(a, &out, "**Example**\n```basalt\n");
            put(a, &out, t.text);
            put(a, &out, "\n```");
        }
        var see: RawList(u8) = .{};
        for t in self.tags {
            if (!(t.tag == "see")) continue;
            if (see.items.len > 0) put(a, &see, ", ");
            put(a, &see, "`");
            put(a, &see, t.name);
            put(a, &see, "`");
            if (t.text.len > 0) {
                put(a, &see, " ");
                put(a, &see, t.text);
            }
        }
        if (see.items.len > 0) {
            section(a, &out);
            put(a, &out, "**See also** ");
            put(a, &out, see.items);
        }
        see.deinit(a);
        return out.to_owned_slice(a);
    }

    /// 说明的头一句（报错的备注里用）：到第一个句号、分号或者换行；一行写满了还没完的也只取这一行
    pub fn headline(self: *const DocComment) []const u8 {
        var s = self.summary;
        if (s.index_of("\n")) |i| s = s[0..i];
        for stop in [_][]const u8{ "。", "；", ". " } { if (s.index_of(stop)) |i| s = s[0..i]; }
        return s.trim_end();
    }

    fn list(
        self: *const DocComment, a: mem.Allocator, out: *RawList(u8), tag: []const u8, title: []const u8,
        prefix: []const u8
    ) void {
        var s: RawList(u8) = .{};
        for t in self.tags {
            if (!(t.tag == tag)) continue;
            put(a, &s, "\n- `");
            put(a, &s, prefix);
            put(a, &s, t.name);
            put(a, &s, "`");
            if (t.text.len > 0) {
                put(a, &s, " — ");
                put(a, &s, t.text);
            }
        }
        if (s.items.len > 0) {
            section(a, out);
            put(a, out, "**");
            put(a, out, title);
            put(a, out, "**");
            put(a, out, s.items);
        }
        s.deinit(a);
    }
};

fn put(a: mem.Allocator, out: *RawList(u8), s: []const u8) void {
    out.append_slice(a, s);
}

// 新的一节：前面有东西时先空一行
fn section(a: mem.Allocator, out: *RawList(u8)) void {
    if (out.items.len > 0) put(a, out, "\n\n");
}

// ---------------------------------------------------------------- 字符串的小工具（同 LLVM 的 StringRef）

fn ltrim_spaces(s: []const u8) []const u8 {
    var b: usize = 0;
    while (b < s.len and s[b] == ' ') b += 1;
    return s[b..];
}

fn rtrim_ws(s: []const u8) []const u8 {
    var e = s.len;
    while (e > 0 and (s[e - 1] == ' ' or s[e - 1] == '\t' or s[e - 1] == '\r')) e -= 1;
    return s[0..e];
}

// 去掉最后的换行和空格
fn trim_trailing_blank_lines(s: []const u8) []const u8 {
    var e = s.len;
    while (e > 0 and (s[e - 1] == '\n' or s[e - 1] == ' ')) e -= 1;
    return s[0..e];
}

// 按 \n 切开（同 llvm::split：结尾的空段也算一段）
fn split_lines(a: mem.Allocator, s: []const u8) [][]const u8 {
    var out = List([]const u8).init(a);
    var start: usize = 0;
    for c, i in s, [0..) {
        if (c != '\n') continue;
        out.push(s[start..i]);
        start = i + 1;
    }
    out.push(s[start..]);
    return out.to_owned_slice();
}

// 去掉各行共同的缩进（例子的代码常整体缩进几格写）
fn dedent(a: mem.Allocator, s: []const u8) []const u8 {
    const lines = split_lines(a, s);
    var common: usize = ~(0 as usize);
    for l in lines {
        if (l.trim().len == 0) continue;
        common = #min(common, l.len - ltrim_spaces(l).len);
    }
    if (common == 0 or common == ~(0 as usize)) return s;
    var out: RawList(u8) = .{};
    for l, i in lines, [0..) {
        if (i > 0) put(a, &out, "\n");
        put(a, &out, if (l.len >= common) l[common..] else ltrim_spaces(l));
    }
    return out.to_owned_slice(a);
}

// 认识的标签（@returns 当 @return）；不认识的给空
fn known_tag(w: []const u8) []const u8 {
    if (w == "returns") return "return";
    for k in ([_][]const u8{ "param", "return", "error", "example", "see", "deprecated" }) {
        if (w == k) return k;
    }
    return "";
}

// 像拼错了的标签（@parm、@throws、@retrun）给出想写的那个；认识的、不像的给空
pub fn suggest_doc_tag(word: []const u8) []const u8 {
    if (word.len == 0 or known_tag(word).len > 0) return "";
    var lower_buf: [64]u8 = undefined;
    if (word.len > lower_buf.len) return "";
    for c, i in word, [0..) { lower_buf[i] = if (c >= 'A' and c <= 'Z') c + 32 else c; }
    const lower = lower_buf[0..word.len];
    const aliases = [_][2][]const u8{ // 别的语言的写法
        .{ "arg", "param" },     .{ "argument", "param" }, .{ "parameter", "param" },  .{ "throws", "error" },
        .{ "throw", "error" },   .{ "raises", "error" },   .{ "exception", "error" },  .{ "examples", "example" },
        .{ "seealso", "see" },   .{ "result", "return" },
    };
    for p in aliases {
        if (lower == p[0]) return p[1];
    }
    for k in ([_][]const u8{ "param", "return", "error", "example", "see" }) { // 编辑距离：短的差 1 个字，长的差 2 个
        const limit: u32 = if (k.len >= 6) 2 else 1;
        if (edit_distance(lower, k) <= limit) return k;
    }
    return "";
}

// ---------------------------------------------------------------- 取文档

// 文档的一行：去掉 // 和它后面的一个空格（块里的去掉共同的缩进）以后的文字，和这一行在文件里的位置
const DocLine = struct {
    text: []const u8,
    span: Span,
};

fn parse(a: mem.Allocator, lines: []DocLine) DocComment {
    var d = DocComment{ .span = .{ .begin = lines[0].span.begin, .end = lines[^1].span.end } };
    var paragraphs = List(RawList(u8)).init(a); // 只放外层的数组；里面每段的文字留给结果
    defer paragraphs.deinit();
    paragraphs.push(.{});
    var tags = List(DocTag).init(a);
    var texts = List(RawList(u8)).init(a); // 每个标签的说明，最后再定（同上，只放外层）
    defer texts.deinit();
    var fence = false; // ``` 围起来的代码块里
    var sample = false; // 缩进的例子里
    var gaps: usize = 0; // 例子里攒着的空行：后面还有例子才算
    var listing = false; // 列表里：缩进是哪一层，留着
    for l in lines {
        const t = l.text;
        const trimmed = t.trim();
        if (trimmed.starts_with("```")) fence = !fence;
        // 行首的 @词：认识的是标签，像拼错了的标签也当标签；别的是正文
        var n: usize = 1;
        const at_word = !fence and trimmed.len > 1 and trimmed[0] == '@' and ascii.is_alpha(trimmed[1]);
        while (at_word and n < trimmed.len and ascii.is_ident(trimmed[n])) n += 1;
        const word: []const u8 = if (at_word) trimmed[1..n] else "";
        const known = known_tag(word);
        if (at_word and (known.len > 0 or suggest_doc_tag(word).len > 0)) {
            var dt = DocTag{ .tag = if (known.len > 0) known else word, .span = l.span };
            var rest = trimmed[n..].trim_start();
            if (dt.tag == "param" or dt.tag == "error" or dt.tag == "see") {
                var k: usize = 0;
                while (k < rest.len and (ascii.is_ident(rest[k]) or rest[k] == '.')) k += 1;
                dt.name = rest[0..k];
                rest = rest[k..].trim_start();
                if (rest.starts_with("\xe2\x80\x94")) { // —
                    rest = rest[3..].trim_start();
                } else if (rest.starts_with("-") or rest.starts_with(":")) {
                    rest = rest[1..].trim_start();
                }
            }
            tags.push(dt);
            var txt: RawList(u8) = .{};
            put(a, &txt, rest);
            texts.push(txt);
            continue;
        }
        if (tags.items.len > 0) { // 标签后面的行接在它的说明后面（@example 照原样留缩进）
            const ts = texts.items;
            const cur = &ts[^1];
            if (cur.items.len > 0) put(a, cur, "\n");
            put(a, cur, if (tags.items[^1].tag == "example") t else trimmed);
            continue;
        }
        const deep = t.len - ltrim_spaces(t).len >= 4;
        if (sample) {
            const p = &paragraphs.items[^1];
            if (trimmed.len == 0) {
                gaps += 1;
                continue;
            }
            if (deep) {
                for _ in [0 .. gaps + 1) { put(a, p, "\n"); }
                put(a, p, t[4..]);
                gaps = 0;
                continue;
            }
            put(a, p, "\n```");
            sample = false;
            paragraphs.push(.{});
        }
        if (trimmed.len == 0 and !fence) {
            if (paragraphs.items[^1].items.len > 0) paragraphs.push(.{});
            continue;
        }
        const starts = paragraphs.items[^1].items.len == 0;
        if (!fence and !trimmed.starts_with("```") and is_bullet(trimmed)) listing = true
        else if (starts and t.len == trimmed.len) listing = false;
        if (deep and !fence and !listing) {
            if (!starts) paragraphs.push(.{});
            put(a, &paragraphs.items[^1], "```basalt\n");
            put(a, &paragraphs.items[^1], t[4..]);
            sample = true;
            gaps = 0;
            continue;
        }
        const p = &paragraphs.items[^1];
        if (p.items.len > 0) put(a, p, "\n");
        put(a, p, if (fence or listing) t else trimmed);
    }
    if (sample) put(a, &paragraphs.items[^1], "\n```");
    for *t, i in tags.items, [0..) {
        t.text = trim_trailing_blank_lines(texts.items[i].items);
        if (t.tag == "example") t.text = dedent(a, t.text);
    }
    d.tags = tags.to_owned_slice();
    var np = paragraphs.items.len;
    if (paragraphs.items[np - 1].items.len == 0) np -= 1;
    if (np > 0) d.summary = paragraphs.items[0].items;
    var body: RawList(u8) = .{};
    for i in [1..np) {
        if (i > 1) put(a, &body, "\n\n");
        put(a, &body, paragraphs.items[i].items);
    }
    d.body = body.to_owned_slice(a);
    return d;
}

// - x、* x、1. x
fn is_bullet(s: []const u8) bool {
    if (s.starts_with("- ") or s.starts_with("* ")) return true;
    var n: usize = 0;
    while (n < s.len and ascii.is_digit(s[n])) n += 1;
    return n > 0 and s[n..].starts_with(". ");
}

// 整行是一个 // 注释（不是块注释开头的 //* 那一行；/// 也算）时给出 // 后面的文字（去掉一个空格）
fn line_comment(line: []const u8) ?[]const u8 {
    var b: usize = 0;
    var e = line.len;
    while (b < e and (line[b] == ' ' or line[b] == '\t' or line[b] == '\r')) b += 1;
    while (e > b and (line[e - 1] == ' ' or line[e - 1] == '\t' or line[e - 1] == '\r')) e -= 1;
    var t = line[b..e];
    if (!t.starts_with("//") or t == "//*") return null;
    t = t[2..];
    if (t.starts_with("/") and !t.starts_with("//") or t.starts_with("! ") or t == "!") t = t[1..]; // ///、//! 写的（照 Rust、Zig 的习惯）同 //
    if (t.starts_with(" ")) t = t[1..];
    return t;
}

fn make_line(f: *const LineIndex, line: u32, text: []const u8) DocLine {
    const begin = f.starts[line - 1];
    return .{ .text, .span = .{ .begin, .end = begin + (f.line_text(line).len as u32) } };
}

// 块注释（open、close 是 //* 和 *// 那两行的行号）的正文：去掉共同的缩进，开头结尾的空行不要
fn block_lines(a: mem.Allocator, f: *const LineIndex, open: u32, close: u32, out: *RawList(DocLine)) void {
    var common: usize = ~(0 as usize);
    var l = open + 1;
    while (l < close) : (l += 1) {
        const t = rtrim_ws(f.line_text(l));
        if (t.trim().len > 0) common = #min(common, t.len - ltrim_spaces(t).len);
    }
    var lines = List(DocLine).init(a);
    l = open + 1;
    while (l < close) : (l += 1) {
        const t = rtrim_ws(f.line_text(l));
        lines.push(make_line(f, l, if (common != ~(0 as usize) and t.len >= common) t[common..] else ltrim_spaces(t)));
    }
    var b: usize = 0;
    var e = lines.items.len;
    while (b < e and lines.items[b].text.trim().len == 0) b += 1;
    while (e > b and lines.items[e - 1].text.trim().len == 0) e -= 1;
    out.append_slice(a, lines.items[b..e]);
    lines.deinit();
}

// 以第 close 行（*//）结尾的块从哪一行开始（嵌套的配对）
fn block_open(f: *const LineIndex, close: u32) ?u32 {
    var depth: u32 = 0;
    var l = close;
    while (l >= 1) : (l -= 1) {
        const m = block_mark(f.text, f.starts[l - 1]);
        if (m == .close) {
            depth += 1;
        } else if (m == .open) {
            depth -%= 1;
            if (depth == 0) return l;
        }
    }
    return null;
}

// 第 line 行（不含）往上紧挨着的一段注释：整行的 // 和 //* … *// 的块，连着的都算；范围连着块的两行记号
fn group_above(a: mem.Allocator, f: *const LineIndex, line: u32) ?DocComment {
    var parts = List(RawList(DocLine)).init(a); // 从下往上
    defer parts.deinit();
    defer {
        for *p in parts.items { p.deinit(a); }
    }
    var top = line;
    var l: u32 = line - 1;
    while (l >= 1) {
        if (block_mark(f.text, f.starts[l - 1]) == .close) {
            const open = block_open(f, l) ?? break;
            var p: RawList(DocLine) = .{};
            block_lines(a, f, open, l, &p);
            parts.push(p);
            top = open;
            l = open - 1;
        } else if (line_comment(f.line_text(l))) |t| {
            var p: RawList(DocLine) = .{};
            p.push(a, make_line(f, l, t));
            parts.push(p);
            top = l;
            l -= 1;
        } else {
            break;
        }
    }
    var lines = List(DocLine).init(a);
    defer lines.deinit();
    var i = parts.items.len;
    while (i > 0) {
        i -= 1;
        lines.append_slice(parts.items[i].items);
    }
    if (lines.items.len == 0) return null;
    var d = parse(a, lines.items);
    d.span = .{ .begin = f.starts[top - 1], .end = f.starts[line - 2] + (f.line_text(line - 1).len as u32) };
    return d;
}

// 这一行只有属性（@inline、@cli.Short('p')，一个或几个）：是下面那个声明的。@cli.Place only: … 后面还有声明，是它自己的
pub fn attributes_only(line: []const u8) bool {
    var rest = line.trim();
    if (!rest.starts_with("@")) return false;
    while (rest.starts_with("@")) {
        var n: usize = 1;
        while (n < rest.len and (ascii.is_ident(rest[n]) or rest[n] == '.')) n += 1;
        if (n < rest.len and rest[n] == '(') {
            var depth: usize = 0;
            var quote: u8 = 0;
            while (n < rest.len) {
                const c = rest[n];
                n += 1;
                if (quote != 0) {
                    if (c == '\\') n += 1 else if (c == quote) quote = 0;
                    continue;
                }
                if (c == '"' or c == '\'') quote = c
                else if (c == '(') depth += 1
                else if (c == ')') { depth -= 1; if (depth == 0) break; }
            }
            if (depth != 0) return false;
        }
        rest = rest[#min(n, rest.len)..].trim_start();
    }
    return rest.len == 0 or rest.starts_with("//");
}

test "只有属性的一行" {
    for x in [_][]const u8{ "@inline", "  @cli.Short('p')", "@a @b(\"x) y\", f(1)) // 说明", "@max(')')" } {
        try #expect(attributes_only(x));
    }
    for x in [_][]const u8{
        "", "port: u16,", "@cli.Place only: []const u8 = \"\",", "@inline fn f() void {}", "@also_called("
    } {
        try #expect(!attributes_only(x));
    }
}

// 从 decl_begin 那一行往上紧挨着的一段注释（中间的属性行跳过）；没有是 null
pub fn doc_before(a: mem.Allocator, f: *const LineIndex, decl_begin: u32) ?DocComment {
    if (decl_begin > f.text.len) return null;
    var line = f.line_of(decl_begin);
    // serve: struct { zone: []const u8, port: u16 }、fn f(a: u8, b: u8)：上面那段说的是外面这个，不是里面的字段、参数
    var open: usize = 0;
    for c in f.text[f.starts[line - 1]..decl_begin] {
        if (c == '{' or c == '(') open += 1
        else if ((c == '}' or c == ')') and open != 0) open -= 1;
    }
    if (open != 0) return null;
    while (line > 1 and attributes_only(f.line_text(line - 1))) line -= 1; // 文档和声明之间的属性行
    return group_above(a, f, line);
}

// 模块的说明：第一行代码之前最后一段注释（紧贴着声明的不算，紧贴着 import 的算）
pub fn module_doc(a: mem.Allocator, f: *const LineIndex) ?DocComment {
    // last / before 是最后两段的最后一行；块和 // 连着的是同一段
    const n = f.count();
    var l: u32 = 1;
    var last: u32 = 0;
    var before: u32 = 0;
    while (l <= n) {
        const t = rtrim_ws(f.line_text(l));
        var b: usize = 0;
        while (b < t.len and (t[b] == ' ' or t[b] == '\t' or t[b] == '\r')) b += 1;
        const begin = l;
        if (b == t.len) {
            l += 1;
        } else if (block_mark(f.text, f.starts[l - 1]) == .open) {
            const end = block_comment_end(f.text, f.starts[l - 1]) ?? return null;
            if (last == 0 or begin != last + 1) before = last;
            last = f.line_of(end - 1);
            l = last + 1;
        } else if (line_comment(f.line_text(l)) != null) {
            while (l <= n and line_comment(f.line_text(l)) != null) l += 1;
            if (last == 0 or begin != last + 1) before = last;
            last = l - 1;
        } else {
            break; // 第一行代码
        }
    }
    if (last != 0 and l <= n and l == last + 1) { // 最后一段紧贴着代码：不是 import 就是那个声明的
        const code = f.line_text(l).trim();
        if (!code.starts_with("import ") and !code.starts_with("pub import ") and !code.starts_with("auto import "))
            last = before;
    }
    if (last == 0) return null;
    return group_above(a, f, last + 1);
}

// 一段源码，空白（含换行）合成一个空格
pub fn collapsed(a: mem.Allocator, s: []const u8, out: *RawList(u8)) void {
    const start = out.items.len;
    var space = false;
    for c in s {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            space = out.items.len > start;
            continue;
        }
        if (space) out.push(a, ' ');
        space = false;
        out.push(a, c);
    }
}

// 函数在源码里的签名（pub fn area(w: u32, h: u32) u32，空白合成一个）；params 不为空时记下每个参数在签名里的 [起, 止)
pub fn fn_signature(a: mem.Allocator, text: []const u8, fd: *const FnDecl, params: ?*RawList([2]u32)) []u8 {
    var s: RawList(u8) = .{};
    if (fd.is_pub) put(a, &s, "pub ");
    put(a, &s, "fn ");
    put(a, &s, fd.name);
    put(a, &s, "(");
    for p, i in fd.params, [0..) {
        if (i > 0) put(a, &s, ", ");
        const begin = s.items.len as u32;
        const last = p.value ?? p.ty;
        if (p.is_comptime) put(a, &s, "comptime ");
        collapsed(a, text[p.span.begin..(if (last != null) last.span.end else p.span.end)], &s);
        if (params != null) params.push(a, .{ begin, s.items.len as u32 });
    }
    put(a, &s, ")");
    if (fd.ret) |r| {
        put(a, &s, " ");
        collapsed(a, text[r.span.begin..r.span.end], &s);
    }
    return s.to_owned_slice(a);
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn find(text: []const u8, what: []const u8) u32 {
    return (text.index_of(what) ?? unreachable) as u32;
}

test "文档注释：贴在声明上面的 // 或 //* … *// 就是文档（中间隔着属性行），隔空行的不是；模块说明是第一行代码之前最后一段没贴着声明的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "// 版权说明\n\n//*\n几何。\n第二行\n*//\n\nimport std.core.io;\n\n// 算面积。\n//\n// 详细的说明，\n// 跨两行。\n// ```\n// @not_a_tag\n// ```\n// @param w - 宽度（像素）\n// @param h: 高度\n//   接着上一行\n// @returns 面积\n// @error overflow 太大了\n// @example\n//     const a = area(3, 4);\n// @see Rect.area\n@inline(.always)\npub fn area(w: u32, h: u32) !u32 { return w * h; }\n    //*\n    算周长。\n      @param w 宽\n      //*\n      嵌套的块\n      *//\n    *//\nfn perimeter(w: u32) u32 { return w * 4; }\n// 隔了空行，不是文档\n\nfn plain() void {}\n";
    const f = LineIndex.init(a, text);
    const d = doc_before(a, &f, find(text, "pub fn")) ?? unreachable;
    try #expect(d.summary == "算面积。");
    try #expect(d.body.index_of("跨两行") != null and d.body.index_of("@not_a_tag") != null);
    try #expect(d.tags.len == 6);
    try #expect(d.param("w").!.text == "宽度（像素）");
    try #expect(d.param("h").!.text == "高度\n接着上一行");
    try #expect(d.first("return").!.text == "面积");
    try #expect(d.first("error").!.name == "overflow" and d.first("example").!.text == "const a = area(3, 4);");
    try #expect(d.first("see").!.name == "Rect.area");
    try #expect(f.line_of(d.param("w").!.span.begin) == 17);
    const md = d.markdown(a);
    try #expect(md.index_of("**Parameters**\n- `w` — 宽度（像素）") != null
        and md.index_of("- `error.overflow` — 太大了") != null);
    const p = doc_before(a, &f, find(text, "fn perimeter")) ?? unreachable;
    try #expect(p.summary == "算周长。" and p.param("w").!.text.starts_with("宽"));
    try #expect(text[p.span.begin..p.span.end].trim().starts_with("//*"));
    try #expect(doc_before(a, &f, find(text, "fn plain")) == null);
    const m = module_doc(a, &f) ?? unreachable;
    try #expect(m.summary == "几何。\n第二行");
    const g_text = "// 只是 f 的\npub fn f() void {}\n"; // 文件开头的注释紧贴着声明：是那个声明的，没有模块说明
    const g = LineIndex.init(a, g_text);
    try #expect(module_doc(a, &g) == null and doc_before(a, &g, find(g_text, "pub fn")) != null);
    const s_text = "/// 开始一个事务\n///\n/// 第二段\npub fn begin() void {}\n"; // /// 写的同 //
    const s = LineIndex.init(a, s_text);
    const sd = doc_before(a, &s, find(s_text, "pub fn")) ?? unreachable;
    try #expect(sd.summary == "开始一个事务" and sd.body == "第二段");
}

test "文档注释：写在一行里的结构体、参数不拿外面那个的说明；一行几个字段的共用一段" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "/// 应答\nserve: struct { zone: u8 },\n/// 宽、高\nw: f32, h: f32,\n/// 加\nfn add(x: i32) i32;\n";
    var f = LineIndex.init(a, text);
    try #expect(doc_before(a, &f, find(text, "serve")).!.summary == "应答"
        and doc_before(a, &f, find(text, "zone")) == null);
    try #expect(doc_before(a, &f, find(text, "h: f32")).!.summary == "宽、高"
        and doc_before(a, &f, find(text, "x: i32")) == null);
}

test "文档注释：行首的 @词 只有认识的和像拼错了的算标签；块和 // 连着的是同一段" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "// 版权\n//*\n模块说明\n*//\n\n//*\n读文件。\n@param path 路径\n*//\n// @derive 的说明，是正文\n// @parm n 拼错了\n// @Throws 别的语言的写法\nfn load(path: []const u8, n: u32) void {}\n";
    const f = LineIndex.init(a, text);
    const d = doc_before(a, &f, find(text, "fn load")) ?? unreachable;
    try #expect(d.summary == "读文件。" and d.param("path") != null);
    try #expect(d.tags.len == 3 and d.tags[1].tag == "parm" and d.tags[2].tag == "Throws");
    try #expect(d.param("path").!.text.index_of("@derive") != null);
    try #expect(text[d.span.begin..d.span.end].starts_with("//*\n读文件"));
    try #expect(suggest_doc_tag("parm") == "param"
        and suggest_doc_tag("Throws") == "error"
        and suggest_doc_tag("retrun") == "return");
    try #expect(suggest_doc_tag("derive").len == 0
        and suggest_doc_tag("todo").len == 0
        and suggest_doc_tag("param").len == 0);
    const m = module_doc(a, &f) ?? unreachable;
    try #expect(m.summary == "版权\n模块说明");
}

test "文档注释：缩进的例子是代码，前面有没有空行都行；中间的空行留着；列表里的缩进是哪一层" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "//*\n连上去：\n    var c = open();\n\n        c.go();\n\n用完关掉。\n\n- 一\n  - 里面\n      接着\n- 二\n\n    x\n*//\nfn f() void {}\n// 平常的。\n//     g(1);\nfn g() void {}\n";
    const f = LineIndex.init(a, text);
    const d = doc_before(a, &f, find(text, "fn f")) ?? unreachable;
    try #expect(d.summary == "连上去：");
    try #expect(d.body == "```basalt\nvar c = open();\n\n    c.go();\n```\n\n用完关掉。\n\n- 一\n  - 里面\n      接着\n- 二\n\n    x");
    const g = doc_before(a, &f, find(text, "fn g")) ?? unreachable;
    try #expect(g.summary == "平常的。" and g.body == "```basalt\ng(1);\n```");
}
