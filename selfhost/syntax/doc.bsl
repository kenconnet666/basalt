//*
文档注释（第十三批“自举”的 ③：语法这一层的最后一块）：照 C++ 版的 compiler/syntax/doc.cpp 改写，写法见 doc.h——
贴在声明上面的一段注释（一串整行的 //，或者 //* … *// 的块；中间可以隔着属性行，隔了空行就不是）就是它的文档，
文件第一行代码之前最后一段没贴着声明的是模块的说明；正文是 Markdown，第一段是概要，
行首的 @param / @return / @error / @example / @see 是块标签（像拼错了的也当标签，检查器报 S108；@example 在测试构建里编成测试，
examples）。包里的测试把仓库里每个 .bsl 两边都取一遍、逐行比到全一样（C 接口的 bs_docs 给 C++ 版的）。字符串都从给的分配器分配（用 Arena）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import .lexer.{Diags, block_mark, block_comment_end};
import .ast.{Span, Node, FnDecl, FieldDecl};
import .ast;
import .parser;

// 文件按行找：每行开头的字节位置（同 C++ 的 SourceFile）
pub const Lines = struct {
    text: []const u8,
    starts: []u32,

    pub fn init(a: mem.Allocator, text: []const u8) Lines {
        var s: List(u32) = .{};
        s.push(a, 0).!;
        for (text, 0..) |ch, i| {
            if (ch == '\n') s.push(a, (i + 1) as u32).!;
        }
        return .{ .text, .starts = s.to_owned_slice(a).! };
    }

    // 从 1 数
    pub fn line_of(self: *const Lines, offset: u32) u32 {
        var lo: usize = 0;
        var hi = self.starts.len;
        while (lo < hi) { // 第一个 > offset 的
            const mid = lo + (hi - lo) / 2;
            if (self.starts[mid] <= offset) lo = mid + 1 else hi = mid;
        }
        return lo as u32;
    }

    // 从 1 数，按码点（中文一个字一列，同 C++ 的 SourceFile::col_of）
    pub fn col_of(self: *const Lines, offset: u32) u32 {
        const begin = self.starts[self.line_of(offset) - 1];
        var col: u32 = 1;
        for (self.text[begin..#min(offset as usize, self.text.len)]) |ch| {
            if (ch & 0xC0 != 0x80) col += 1;
        }
        return col;
    }

    // 不含换行
    pub fn line_text(self: *const Lines, line: u32) []const u8 {
        if (line == 0 or line > self.starts.len) return "";
        const begin = self.starts[line - 1];
        const end: u32 = if (line < self.starts.len) self.starts[line] - 1 else (self.text.len as u32);
        return self.text[begin..end];
    }

    fn count(self: *const Lines) u32 {
        return self.starts.len as u32;
    }
};

pub const DocTag = struct {
    tag: []const u8, // param / return / error / example / see / deprecated，别的是拼错了的
    name: []const u8 = "", // @param、@error 的名字
    text: []const u8 = "", // 说明（几行的用 \n 连；@example 是原样的代码）
    span: Span = .{}, // 标签那一行
    at: u32 = 0, // 文件里 @ 的位置
    code: []Span = &.{}, // @example：每行代码在文件里的位置（去掉注释的记号以后的那段）
};

pub const DocComment = struct {
    span: Span = .{},
    summary: []const u8 = "", // 第一段
    body: []const u8 = "", // 后面的段落（Markdown），不含标签
    tags: []DocTag = &.{},

    pub fn param(self: *const DocComment, name: []const u8) ?*const DocTag {
        for (self.tags) |*t| {
            if (t.tag == "param" and t.name == name) return t;
        }
        return null;
    }

    pub fn first(self: *const DocComment, tag: []const u8) ?*const DocTag {
        for (self.tags) |*t| {
            if (t.tag == tag) return t;
        }
        return null;
    }

    // 给悬停、basalt doc：正文，再 Parameters / Returns / Errors / Example / See also
    pub fn markdown(self: *const DocComment, a: mem.Allocator) []u8 {
        var out: List(u8) = .{};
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
        for (self.tags) |t| {
            if (!(t.tag == "example")) continue;
            section(a, &out);
            put(a, &out, "**Example**\n```basalt\n");
            put(a, &out, t.text);
            put(a, &out, "\n```");
        }
        var see: List(u8) = .{};
        for (self.tags) |t| {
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
        return out.to_owned_slice(a).!;
    }

    fn list(self: *const DocComment, a: mem.Allocator, out: *List(u8), tag: []const u8, title: []const u8, prefix: []const u8) void {
        var s: List(u8) = .{};
        for (self.tags) |t| {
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

fn put(a: mem.Allocator, out: *List(u8), s: []const u8) void {
    out.append_slice(a, s).!;
}

// 新的一节：前面有东西时先空一行
fn section(a: mem.Allocator, out: *List(u8)) void {
    if (out.items.len > 0) put(a, out, "\n\n");
}

// ---------------------------------------------------------------- 字符串的小工具（同 LLVM 的 StringRef）

fn is_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0b or c == 0x0c or c == '\r';
}

fn trim(s: []const u8) []const u8 {
    var b: usize = 0;
    var e = s.len;
    while (b < e and is_space(s[b])) b += 1;
    while (e > b and is_space(s[e - 1])) e -= 1;
    return s[b..e];
}

fn ltrim(s: []const u8) []const u8 {
    var b: usize = 0;
    while (b < s.len and is_space(s[b])) b += 1;
    return s[b..];
}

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

fn is_alpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn ident_char(c: u8) bool {
    return is_alpha(c) or (c >= '0' and c <= '9') or c == '_';
}

// 去掉最后的换行和空格
fn trim_trailing_blank_lines(s: []const u8) []const u8 {
    var e = s.len;
    while (e > 0 and (s[e - 1] == '\n' or s[e - 1] == ' ')) e -= 1;
    return s[0..e];
}

// 按 \n 切开（同 llvm::split：结尾的空段也算一段）
fn split_lines(a: mem.Allocator, s: []const u8) [][]const u8 {
    var out: List([]const u8) = .{};
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c != '\n') continue;
        out.push(a, s[start..i]).!;
        start = i + 1;
    }
    out.push(a, s[start..]).!;
    return out.to_owned_slice(a).!;
}

// 去掉各行共同的缩进（例子的代码常整体缩进几格写）
fn dedent(a: mem.Allocator, s: []const u8) []const u8 {
    const lines = split_lines(a, s);
    var common: usize = ~(0 as usize);
    for (lines) |l| {
        if (trim(l).len == 0) continue;
        common = #min(common, l.len - ltrim_spaces(l).len);
    }
    if (common == 0 or common == ~(0 as usize)) return s;
    var out: List(u8) = .{};
    for (lines, 0..) |l, i| {
        if (i > 0) put(a, &out, "\n");
        put(a, &out, if (l.len >= common) l[common..] else ltrim_spaces(l));
    }
    return out.to_owned_slice(a).!;
}

// 认识的标签（@returns 当 @return）；不认识的给空
fn known_tag(w: []const u8) []const u8 {
    if (w == "returns") return "return";
    for ([_][]const u8{ "param", "return", "error", "example", "see", "deprecated" }) |k| {
        if (w == k) return k;
    }
    return "";
}

// 编辑距离（插入、删除、替换各算 1）
fn edit_distance(x: []const u8, y: []const u8) u32 {
    var prev: [64]u32 = undefined;
    var row: [64]u32 = undefined;
    if (y.len + 1 > 64) return 99;
    for (0 .. y.len + 1) |j| prev[j] = j as u32;
    for (x, 0..) |cx, i| {
        row[0] = (i + 1) as u32;
        for (y, 0..) |cy, j| {
            const sub = prev[j] + (if (cx == cy) 0 else 1);
            row[j + 1] = #min(#min(prev[j + 1] + 1, row[j] + 1), sub);
        }
        for (0 .. y.len + 1) |j| prev[j] = row[j];
    }
    return prev[y.len];
}

// 像拼错了的标签（@parm、@throws、@retrun）给出想写的那个；认识的、不像的给空
pub fn suggest_doc_tag(word: []const u8) []const u8 {
    if (word.len == 0 or known_tag(word).len > 0) return "";
    var lower_buf: [64]u8 = undefined;
    if (word.len > lower_buf.len) return "";
    for (word, 0..) |c, i| lower_buf[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    const lower = lower_buf[0..word.len];
    const aliases = [_][2][]const u8{ // 别的语言的写法
        .{ "arg", "param" },     .{ "argument", "param" }, .{ "parameter", "param" },  .{ "throws", "error" },
        .{ "throw", "error" },   .{ "raises", "error" },   .{ "exception", "error" },  .{ "examples", "example" },
        .{ "seealso", "see" },   .{ "result", "return" },
    };
    for (aliases) |p| {
        if (lower == p[0]) return p[1];
    }
    for ([_][]const u8{ "param", "return", "error", "example", "see" }) |k| { // 编辑距离：短的差 1 个字，长的差 2 个
        const limit: u32 = if (k.len >= 6) 2 else 1;
        if (edit_distance(lower, k) <= limit) return k;
    }
    return "";
}

// ---------------------------------------------------------------- 取文档

// 文档的一行：去掉 // 和它后面的一个空格（块里的去掉共同的缩进）以后的文字，这一行在文件里的位置，文字从哪个字节开始
const DocLine = struct {
    text: []const u8,
    span: Span,
    at: u32,
};

fn parse(a: mem.Allocator, lines: []DocLine) DocComment {
    var d = DocComment{ .span = .{ .begin = lines[0].span.begin, .end = lines[lines.len - 1].span.end } };
    var paragraphs: List(List(u8)) = .{}; // 只放外层的数组；里面每段的文字留给结果
    defer paragraphs.deinit(a);
    paragraphs.push(a, .{}).!;
    var tags: List(DocTag) = .{};
    var texts: List(List(u8)) = .{}; // 每个标签的说明，最后再定（同上，只放外层）
    defer texts.deinit(a);
    var codes: List(List(Span)) = .{}; // 每个标签的代码行的位置（只有 @example 的有）
    defer codes.deinit(a);
    var fence = false; // ``` 围起来的代码块里
    for (lines) |l| {
        const t = l.text;
        const trimmed = trim(t);
        if (trimmed.starts_with("```")) fence = !fence;
        // 行首的 @词：认识的是标签，像拼错了的标签也当标签；别的是正文
        var n: usize = 1;
        const at_word = !fence and trimmed.len > 1 and trimmed[0] == '@' and is_alpha(trimmed[1]);
        while (at_word and n < trimmed.len and ident_char(trimmed[n])) n += 1;
        const word: []const u8 = if (at_word) trimmed[1..n] else "";
        const known = known_tag(word);
        if (at_word and (known.len > 0 or suggest_doc_tag(word).len > 0)) {
            var dt = DocTag{ .tag = if (known.len > 0) known else word, .span = l.span, .at = l.at + ((t.len - ltrim(t).len) as u32) };
            var rest = ltrim(trimmed[n..]);
            if (dt.tag == "param" or dt.tag == "error" or dt.tag == "see") {
                var k: usize = 0;
                while (k < rest.len and (ident_char(rest[k]) or rest[k] == '.')) k += 1;
                dt.name = rest[0..k];
                rest = ltrim(rest[k..]);
                if (rest.starts_with("\xe2\x80\x94")) { // —
                    rest = ltrim(rest[3..]);
                } else if (rest.starts_with("-") or rest.starts_with(":")) {
                    rest = ltrim(rest[1..]);
                }
            }
            tags.push(a, dt).!;
            var txt: List(u8) = .{};
            put(a, &txt, rest);
            texts.push(a, txt).!;
            codes.push(a, .{}).!;
            continue;
        }
        if (tags.items.len > 0) { // 标签后面的行接在它的说明后面（@example 照原样留缩进）
            const cur = &texts.items[texts.items.len - 1];
            if (cur.items.len > 0) put(a, cur, "\n");
            const example = tags.items[tags.items.len - 1].tag == "example";
            put(a, cur, if (example) t else trimmed);
            if (example) codes.items[codes.items.len - 1].push(a, .{ .begin = l.at, .end = l.at + (t.len as u32) }).!;
            continue;
        }
        if (trimmed.len == 0 and !fence) {
            if (paragraphs.items[paragraphs.items.len - 1].items.len > 0) paragraphs.push(a, .{}).!;
            continue;
        }
        const p = &paragraphs.items[paragraphs.items.len - 1];
        if (p.items.len > 0) put(a, p, "\n");
        put(a, p, if (fence) t else trimmed);
    }
    for (tags.items, 0..) |*t, i| {
        t.text = trim_trailing_blank_lines(texts.items[i].items);
        if (t.tag == "example") {
            t.text = dedent(a, t.text);
            t.code = codes.items[i].to_owned_slice(a).!;
        }
    }
    d.tags = tags.to_owned_slice(a).!;
    var np = paragraphs.items.len;
    if (paragraphs.items[np - 1].items.len == 0) np -= 1;
    if (np > 0) d.summary = paragraphs.items[0].items;
    var body: List(u8) = .{};
    for (1..np) |i| {
        if (i > 1) put(a, &body, "\n\n");
        put(a, &body, paragraphs.items[i].items);
    }
    d.body = body.to_owned_slice(a).!;
    return d;
}

// 整行是一个 // 注释（不是块注释开头的 //* 那一行）时给出 // 后面的文字（去掉一个空格）
fn line_comment(line: []const u8) ?[]const u8 {
    var b: usize = 0;
    var e = line.len;
    while (b < e and (line[b] == ' ' or line[b] == '\t' or line[b] == '\r')) b += 1;
    while (e > b and (line[e - 1] == ' ' or line[e - 1] == '\t' or line[e - 1] == '\r')) e -= 1;
    var t = line[b..e];
    if (!t.starts_with("//") or t == "//*") return null;
    t = t[2..];
    if (t.starts_with(" ")) t = t[1..];
    return t;
}

fn make_line(f: *const Lines, line: u32, text: []const u8) DocLine {
    const begin = f.starts[line - 1];
    const p = #int_from_ptr(text.ptr); // text 是这一行的一段
    const base = #int_from_ptr(f.text.ptr);
    const at = if (text.len > 0 and p >= base and p - base <= f.text.len) (p - base) as u32 else begin;
    return .{ .text, .span = .{ .begin, .end = begin + (f.line_text(line).len as u32) }, .at };
}

// 块注释（open、close 是 //* 和 *// 那两行的行号）的正文：去掉共同的缩进，开头结尾的空行不要
fn block_lines(a: mem.Allocator, f: *const Lines, open: u32, close: u32, out: *List(DocLine)) void {
    var common: usize = ~(0 as usize);
    var l = open + 1;
    while (l < close) : (l += 1) {
        const t = rtrim_ws(f.line_text(l));
        if (trim(t).len > 0) common = #min(common, t.len - ltrim_spaces(t).len);
    }
    var lines: List(DocLine) = .{};
    l = open + 1;
    while (l < close) : (l += 1) {
        const t = rtrim_ws(f.line_text(l));
        lines.push(a, make_line(f, l, if (common != ~(0 as usize) and t.len >= common) t[common..] else ltrim_spaces(t))).!;
    }
    var b: usize = 0;
    var e = lines.items.len;
    while (b < e and trim(lines.items[b].text).len == 0) b += 1;
    while (e > b and trim(lines.items[e - 1].text).len == 0) e -= 1;
    out.append_slice(a, lines.items[b..e]).!;
    lines.deinit(a);
}

// 以第 close 行（*//）结尾的块从哪一行开始（嵌套的配对）
fn block_open(f: *const Lines, close: u32) ?u32 {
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
fn group_above(a: mem.Allocator, f: *const Lines, line: u32) ?DocComment {
    var parts: List(List(DocLine)) = .{}; // 从下往上
    defer {
        for (parts.items) |*p| p.deinit(a);
        parts.deinit(a);
    }
    var top = line;
    var l: u32 = line - 1;
    while (l >= 1) {
        if (block_mark(f.text, f.starts[l - 1]) == .close) {
            const open = block_open(f, l) orelse break;
            var p: List(DocLine) = .{};
            block_lines(a, f, open, l, &p);
            parts.push(a, p).!;
            top = open;
            l = open - 1;
        } else if (line_comment(f.line_text(l))) |t| {
            var p: List(DocLine) = .{};
            p.push(a, make_line(f, l, t)).!;
            parts.push(a, p).!;
            top = l;
            l -= 1;
        } else {
            break;
        }
    }
    var lines: List(DocLine) = .{};
    defer lines.deinit(a);
    var i = parts.items.len;
    while (i > 0) {
        i -= 1;
        lines.append_slice(a, parts.items[i].items).!;
    }
    if (lines.items.len == 0) return null;
    var d = parse(a, lines.items);
    d.span = .{ .begin = f.starts[top - 1], .end = f.starts[line - 2] + (f.line_text(line - 1).len as u32) };
    return d;
}

// 从 decl_begin 那一行往上紧挨着的一段注释（中间的属性行跳过）；没有是 null
pub fn doc_before(a: mem.Allocator, f: *const Lines, decl_begin: u32) ?DocComment {
    if (decl_begin > f.text.len) return null;
    var line = f.line_of(decl_begin);
    while (line > 1 and trim(f.line_text(line - 1)).starts_with("@")) line -= 1; // 文档和声明之间的属性行
    return group_above(a, f, line);
}

// ---------------------------------------------------------------- 文档里的例子当测试（docs/build.md 第 3 节）

// 一个模块的 @example 合成的测试源码（测试构建里当这个文件的一个附属模块，load.bsl 的 add_examples）：
// 和原文一样长、换行在同样的地方，例子的代码在原来的字节位置上（去掉注释的记号），别的都换成空格；
// 每个例子是一个 test 块：test""{ 写在 @example 那个词上，} 写在代码后面那行起第一个空着的地方（同一行后面可能是代码里的 // 注释）。
// 这样诊断、调试信息、修复按原文件的位置算都对。owners 是每个测试属于谁（Rect.area；模块说明里的是 ""），按先后；没有例子是 null
pub const Examples = struct {
    text: []u8,
    owners: [][]const u8,
};

const Found = struct {
    tag: DocTag,
    owner: []const u8,
};

pub fn examples(a: mem.Allocator, f: *const Lines, m: *const ast.Module) ?Examples {
    if (f.text.index_of("@example") == null) return null;
    var found: List(Found) = .{};
    defer found.deinit(a);
    if (module_doc(a, f)) |d| add_examples(a, &found, d, "");
    collect_examples(a, f, m.decls, "", &found);
    if (found.items.len == 0) return null;
    for (1..found.items.len) |i| { // 按位置排（一般已经是）
        var k = i;
        while (k > 0 and found.items[k - 1].tag.at > found.items[k].tag.at) : (k -= 1) {
            const t = found.items[k];
            found.items[k] = found.items[k - 1];
            found.items[k - 1] = t;
        }
    }
    const n = f.text.len;
    var out: List(u8) = .{};
    for (f.text) |ch| out.push(a, if (ch == '\n' or ch == '\r') ch else ' ').!;
    const owners = mem.alloc(a, []const u8, found.items.len).!;
    var pending = false; // 上一个的 } 没地方放：和这个的开头写在一起
    for (found.items, 0..) |x, k| {
        owners[k] = x.owner;
        const open: []const u8 = if (pending) "}test\"\"{" else "test\"\"{"; // @example 至少 8 个字节
        pending = false;
        mem.copy(out.items[x.tag.at .. x.tag.at + open.len], open);
        var cursor = x.tag.at + (open.len as u32);
        for (x.tag.code) |s| {
            mem.copy(out.items[s.begin..s.end], f.text[s.begin..s.end]);
            if (s.end > s.begin) cursor = s.end;
        }
        const limit: usize = if (k + 1 < found.items.len) f.starts[f.line_of(found.items[k + 1].tag.at) - 1] else n;
        var p: usize = cursor;
        while (p < n and f.text[p] != '\n') p += 1;
        while (p < limit and out.items[p] != ' ') p += 1;
        if (p < limit) {
            out.items[p] = '}';
        } else if (k + 1 < found.items.len) {
            pending = true;
        } else {
            out.push(a, '}').!; // 文件在例子后面就完了：接在末尾（不挪前面的位置）
        }
    }
    return .{ .text = out.to_owned_slice(a).!, .owners };
}

fn add_examples(a: mem.Allocator, out: *List(Found), d: DocComment, owner: []const u8) void {
    for (d.tags) |t| {
        if (t.tag == "example") out.push(a, .{ .tag = t, .owner }).!;
    }
}

// 声明（函数、常量 / 变量，类型和接口里的也算）上面的文档里的例子
fn collect_examples(a: mem.Allocator, f: *const Lines, decls: []*Node, outer: []const u8, out: *List(Found)) void {
    for (decls) |d| {
        switch (d.data) {
            .fn_decl => |fd| {
                if (fd.is_test) continue;
                if (doc_before(a, f, d.span.begin)) |doc| add_examples(a, out, doc, qualified(a, outer, fd.name));
            },
            .var_decl => |v| {
                if (v.name.len == 0) continue;
                const name = qualified(a, outer, v.name);
                if (doc_before(a, f, d.span.begin)) |doc| add_examples(a, out, doc, name);
                if (v.value) |x| switch (x.data) {
                    .container_type => |c| collect_examples(a, f, c.decls, name, out),
                    .interface_type => |i| collect_examples(a, f, i.methods, name, out),
                    else => {},
                };
            },
            else => {},
        }
    }
}

fn qualified(a: mem.Allocator, outer: []const u8, name: []const u8) []const u8 {
    if (outer.len == 0) return name;
    return fmt.alloc_print(a, $"{outer}.{name}").!;
}

// 模块的说明：第一行代码之前最后一段注释（紧贴着声明的不算，紧贴着 import 的算）
pub fn module_doc(a: mem.Allocator, f: *const Lines) ?DocComment {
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
            const end = block_comment_end(f.text, f.starts[l - 1]) orelse return null;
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
        const code = trim(f.line_text(l));
        if (!code.starts_with("import ") and !code.starts_with("pub import ") and !code.starts_with("auto import ")) last = before;
    }
    if (last == 0) return null;
    return group_above(a, f, last + 1);
}

// 一段源码，空白（含换行）合成一个空格
pub fn collapsed(a: mem.Allocator, s: []const u8, out: *List(u8)) void {
    const start = out.items.len;
    var space = false;
    for (s) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            space = out.items.len > start;
            continue;
        }
        if (space) out.push(a, ' ').!;
        space = false;
        out.push(a, c).!;
    }
}

// 函数在源码里的签名（pub fn area(w: u32, h: u32) u32，空白合成一个）；params 不为空时记下每个参数在签名里的 [起, 止)
pub fn fn_signature(a: mem.Allocator, text: []const u8, fd: *const FnDecl, params: ?*List([2]u32)) []u8 {
    var s: List(u8) = .{};
    if (fd.is_pub) put(a, &s, "pub ");
    if (fd.is_async) put(a, &s, "async ");
    put(a, &s, "fn ");
    put(a, &s, fd.name);
    put(a, &s, "(");
    for (fd.params, 0..) |p, i| {
        if (i > 0) put(a, &s, ", ");
        const begin = s.items.len as u32;
        const last = p.value orelse p.ty;
        if (p.is_comptime) put(a, &s, "comptime ");
        collapsed(a, text[p.span.begin..(if (last) |x| x.span.end else p.span.end)], &s);
        if (params) |ps| ps.push(a, .{ begin, s.items.len as u32 }).!;
    }
    put(a, &s, ")");
    if (fd.ret) |r| {
        put(a, &s, " ");
        collapsed(a, text[r.span.begin..r.span.end], &s);
    }
    return s.to_owned_slice(a).!;
}

// ---------------------------------------------------------------- 转储

fn dump_doc(a: mem.Allocator, out: *List(u8), d: ?DocComment) mem.Error!void {
    const doc = d orelse {
        try out.append_slice(a, "  none\n");
        return;
    };
    try out.append_slice(a, "  span ");
    try ast.put_span(a, out, doc.span);
    try out.append_slice(a, "\n  summary ");
    try ast.quote(a, out, doc.summary);
    try out.append_slice(a, "\n  body ");
    try ast.quote(a, out, doc.body);
    try out.append_slice(a, "\n");
    for (doc.tags) |t| {
        try out.append_slice(a, "  tag ");
        try ast.quote(a, out, t.tag);
        try out.append_slice(a, " ");
        try ast.quote(a, out, t.name);
        try out.append_slice(a, " ");
        try ast.quote(a, out, t.text);
        try out.append_slice(a, " ");
        try ast.put_span(a, out, t.span);
        try out.append_slice(a, "\n");
    }
    try out.append_slice(a, "  markdown ");
    try ast.quote(a, out, doc.markdown(a));
    try out.append_slice(a, "\n");
}

// “种类 名字 起”一行
fn head(a: mem.Allocator, out: *List(u8), what: []const u8, name: []const u8, begin: u32) mem.Error!void {
    try out.append_slice(a, what);
    try out.append_slice(a, " ");
    try ast.quote(a, out, name);
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    var x = begin;
    while (true) {
        buf[15 - n] = #trunc(u8, '0' + x % 10);
        n += 1;
        x /= 10;
        if (x == 0) break;
    }
    try out.append_slice(a, " ");
    try out.append_slice(a, buf[16 - n ..]);
    try out.append_slice(a, "\n");
}

fn field_docs(a: mem.Allocator, f: *const Lines, out: *List(u8), fs: []FieldDecl) mem.Error!void {
    for (fs) |fd| {
        try head(a, out, "field", fd.name, fd.span.begin);
        try dump_doc(a, out, doc_before(a, f, fd.span.begin));
    }
}

// 同 C 接口的 bs_docs：模块的说明，每个函数、变量、字段、接口的关联类型的文档，函数另带签名；结果从 a 分配
pub fn dump(a: mem.Allocator, text: []const u8) mem.Error![]u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator(); // 树、文档、转储都在这里，最后拷一份给 a
    var diags = Diags{ .a };
    defer diags.deinit();
    const m = parser.parse(al, text, &diags);
    const f = Lines.init(al, text);
    var out: List(u8) = .{};
    defer out.deinit(al);
    try out.append_slice(al, "module\n");
    try dump_doc(al, &out, module_doc(al, &f));
    var nodes: List(*Node) = .{};
    defer nodes.deinit(al);
    for (m.decls) |d| try ast.walk(al, d, &nodes);
    for (nodes.items) |n| {
        switch (n.data) {
            .fn_decl => |fd| {
                try head(al, &out, "fn", fd.name, n.span.begin);
                try dump_doc(al, &out, doc_before(al, &f, n.span.begin));
                var ps: List([2]u32) = .{};
                defer ps.deinit(al);
                const sig = fn_signature(al, text, fd, &ps);
                try out.append_slice(al, "  signature ");
                try ast.quote(al, &out, sig);
                for (ps.items) |p| {
                    try out.append_slice(al, " ");
                    try ast.put_span(al, &out, .{ .begin = p[0], .end = p[1] });
                }
                try out.append_slice(al, "\n");
            },
            .var_decl => |vd| {
                try head(al, &out, "var", vd.name, n.span.begin);
                try dump_doc(al, &out, doc_before(al, &f, n.span.begin));
            },
            .container_type => |c| try field_docs(al, &f, &out, c.fields),
            .interface_type => |i| try field_docs(al, &f, &out, i.assoc),
            else => {},
        }
    }
    return mem.dupe(a, u8, out.items);
}

// ---------------------------------------------------------------- 测试

import std.core.io;
import std.core.io.process;
import std.core.testing;
import .lexer;
import ..capi;

fn find(text: []const u8, what: []const u8) u32 {
    return (text.index_of(what) orelse unreachable) as u32;
}

test "文档注释：贴在声明上面的 // 或 //* … *// 就是文档（中间隔着属性行），隔空行的不是；模块说明是第一行代码之前最后一段没贴着声明的（C++ 的用例照搬）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "// 版权说明\n\n//*\n几何。\n第二行\n*//\n\nimport std.core.io;\n\n// 算面积。\n//\n// 详细的说明，\n// 跨两行。\n// ```\n// @not_a_tag\n// ```\n// @param w - 宽度（像素）\n// @param h: 高度\n//   接着上一行\n// @returns 面积\n// @error overflow 太大了\n// @example\n//     const a = area(3, 4);\n// @see Rect.area\n@inline(.always)\npub fn area(w: u32, h: u32) !u32 { return w * h; }\n    //*\n    算周长。\n      @param w 宽\n      //*\n      嵌套的块\n      *//\n    *//\nfn perimeter(w: u32) u32 { return w * 4; }\n// 隔了空行，不是文档\n\nfn plain() void {}\n";
    const f = Lines.init(a, text);
    const d = doc_before(a, &f, find(text, "pub fn")) orelse unreachable;
    try #expect(d.summary == "算面积。");
    try #expect(d.body.index_of("跨两行") != null and d.body.index_of("@not_a_tag") != null);
    try #expect(d.tags.len == 6);
    try #expect(d.param("w").?.text == "宽度（像素）");
    try #expect(d.param("h").?.text == "高度\n接着上一行");
    try #expect(d.first("return").?.text == "面积");
    try #expect(d.first("error").?.name == "overflow" and d.first("example").?.text == "const a = area(3, 4);");
    try #expect(d.first("see").?.name == "Rect.area");
    try #expect(f.line_of(d.param("w").?.span.begin) == 17);
    const md = d.markdown(a);
    try #expect(md.index_of("**Parameters**\n- `w` — 宽度（像素）") != null and md.index_of("- `error.overflow` — 太大了") != null);
    const p = doc_before(a, &f, find(text, "fn perimeter")) orelse unreachable;
    try #expect(p.summary == "算周长。" and p.param("w").?.text.starts_with("宽"));
    try #expect(trim(text[p.span.begin..p.span.end]).starts_with("//*"));
    try #expect(doc_before(a, &f, find(text, "fn plain")) == null);
    const m = module_doc(a, &f) orelse unreachable;
    try #expect(m.summary == "几何。\n第二行");
    const g_text = "// 只是 f 的\npub fn f() void {}\n"; // 文件开头的注释紧贴着声明：是那个声明的，没有模块说明
    const g = Lines.init(a, g_text);
    try #expect(module_doc(a, &g) == null and doc_before(a, &g, find(g_text, "pub fn")) != null);
}

test "文档注释：行首的 @词 只有认识的和像拼错了的算标签；块和 // 连着的是同一段（C++ 的用例照搬）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "// 版权\n//*\n模块说明\n*//\n\n//*\n读文件。\n@param path 路径\n*//\n// @derive 的说明，是正文\n// @parm n 拼错了\n// @Throws 别的语言的写法\nfn load(path: []const u8, n: u32) void {}\n";
    const f = Lines.init(a, text);
    const d = doc_before(a, &f, find(text, "fn load")) orelse unreachable;
    try #expect(d.summary == "读文件。" and d.param("path") != null);
    try #expect(d.tags.len == 3 and d.tags[1].tag == "parm" and d.tags[2].tag == "Throws");
    try #expect(d.param("path").?.text.index_of("@derive") != null);
    try #expect(text[d.span.begin..d.span.end].starts_with("//*\n读文件"));
    try #expect(suggest_doc_tag("parm") == "param" and suggest_doc_tag("Throws") == "error" and suggest_doc_tag("retrun") == "return");
    try #expect(suggest_doc_tag("derive").len == 0 and suggest_doc_tag("todo").len == 0 and suggest_doc_tag("param").len == 0);
    const m = module_doc(a, &f) orelse unreachable;
    try #expect(m.summary == "版权\n模块说明");
}

fn same(a: mem.Allocator, cc: *const capi.Compiler, name: []const u8, text: []const u8) !bool {
    const mine = try dump(a, text);
    defer mem.free(a, mine);
    const theirs = try cc.docs_dump(a, text);
    defer mem.free(a, theirs);
    return lexer.same_dump(name, mine, theirs);
}

test "自举的文档注释：仓库里的每个 .bsl（整个、截在一半处）都和 C++ 版取得一样：模块说明、每个声明的文档和 Markdown、函数的签名" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return;
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var files: List([]const u8) = .{};
    defer files.deinit(al);
    try lexer.repo_files(al, #src().file, &files);
    var bad: u32 = 0;
    for (files.items) |f| {
        const text = try io.read_file(io.blocking(), al, f);
        if (lexer.stage0_syntax(text)) continue; // C++ 版的第 0 级分析不了的语法
        if (!(try same(al, &cc, f, text))) bad += 1;
        if (!(try same(al, &cc, f, text[0 .. text.len / 2]))) bad += 1;
    }
    try #expect(bad == 0);
}
