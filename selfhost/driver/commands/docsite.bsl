//*
basalt doc --html：同样的内容写成一个网站（2026-12-29，自己定的）——左边是模块和这一页里的声明，上面能搜全部的名字，代码上了色，亮暗跟着系统。
就是一堆文件：双击 index.html 能看，放到哪个静态的地方都行。搜索的名字在 names.js 里（不用 fetch：直接从磁盘打开也能搜）。
Markdown 是 docgen.bsl 出的那份，std.markdown 转的。
*//

import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.collections.{List};
import std.io;
import std.markdown;
import basalt.syntax.lexer;

/// 一页：模块的名字、它的 Markdown、说明的第一句
pub const Page = struct { name: []const u8, text: []const u8, summary: []const u8 };

const Name = struct { n: []const u8, k: []const u8, p: []const u8, h: []const u8 }; // 名字、种类、哪一页、锚点

pub fn write_site(@arena a: mem.Allocator, out_dir: []const u8, root: []const u8, pages: []const Page) !void {
    const fs = io.blocking();
    var names = List(Name).init(a);
    for p in pages {
        var doc = markdown.parse(a, p.text);
        defer doc.deinit();
        names.push(.{ .n = p.name, .k = "module", .p = p.name, .h = "" });
        const marks = doc.headings();
        for h in marks {
            if (h.level == 1) continue;
            const two = h.title.split_once(" "); // “fn parse”“struct Node”；方法是“Node.append”
            names.push(.{
                .n = mem.dupe(a, u8, if (h.level == 2 and two != null) two.tail else h.title),
                .k = if (h.level == 2 and two != null) mem.dupe(a, u8, two.head) else "", .p = p.name,
                .h = mem.dupe(a, u8, h.id)
            });
        }
        var body = List(u8).init(a);
        try doc.to_html(body.writer(), .{ .heading_ids = true, .join_wide = true, .code = colored });
        try page(a, fs, out_dir, root, pages, p.name, body.items, marks);
    }
    var front = List(u8).init(a);
    front.print($"<h1>{escaped(a, root)}</h1>\n<dl class=\"modules\">\n");
    for p in pages {
        front.print($"<dt><a href=\"{p.name}.html\">{p.name}</a></dt><dd>{line_html(a, p.summary)}</dd>\n");
    }
    front.append_slice("</dl>\n");
    try page(a, fs, out_dir, root, pages, "", front.items, &.{});
    const list = try json.to_text(a, names.items);
    try io.write_atomic(fs, a, io.path.join(a, out_dir, "names.js"), fmt.alloc_print(a, $"const names = {list};\n"));
    try io.write_atomic(fs, a, io.path.join(a, out_dir, "doc.css"), #embed_file("docsite.css"));
    try io.write_atomic(fs, a, io.path.join(a, out_dir, "doc.js"), #embed_file("docsite.js"));
}

// 一页的外框；name 空的是首页
fn page(
    @arena a: mem.Allocator, fs: io.Io, out_dir: []const u8, root: []const u8, pages: []const Page, name: []const u8,
    body: []const u8, marks: []const markdown.Heading
) !void {
    var s = List(u8).init(a);
    const title = if (name.len == 0) root else name;
    s.print($"<!doctype html>\n<html>\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>{escaped(a, title)}</title>\n<link rel=\"stylesheet\" href=\"doc.css\">\n</head>\n<body>\n<nav>\n<a class=\"home\" href=\"index.html\">{escaped(a, root)}</a>\n<input id=\"find\" type=\"search\" placeholder=\"Search  /\" autocomplete=\"off\">\n<ul id=\"found\" hidden></ul>\n<ul id=\"tree\">\n");
    for p in pages {
        const here = p.name == name;
        s.print($"<li><a{if (here) " class=\"here\"" else ""} href=\"{p.name}.html\">{p.name}</a>");
        if (here and marks.len > 1) {
            s.append_slice("\n<ul>\n");
            for h in marks {
                if (h.level == 2) s.print($"<li><a href=\"#{h.id}\">{escaped(a, h.title)}</a></li>\n");
            }
            s.append_slice("</ul>\n");
        }
        s.append_slice("</li>\n");
    }
    s.print($"</ul>\n</nav>\n<main>\n{body}</main>\n<script src=\"names.js\"></script>\n<script src=\"doc.js\"></script>\n</body>\n</html>\n");
    const file = fmt.alloc_print(a, $"{if (name.len == 0) "index" else name}.html");
    try io.write_atomic(fs, a, io.path.join(a, out_dir, file), s.items);
}

fn escaped(@arena a: mem.Allocator, s: []const u8) []const u8 {
    return s.replace(a, "&", "&amp;").replace(a, "<", "&lt;").replace(a, ">", "&gt;");
}

// 一行 Markdown（概要）写成网页：不要外面的 <p>
fn line_html(@arena a: mem.Allocator, s: []const u8) []const u8 {
    var doc = markdown.parse(a, s);
    defer doc.deinit();
    var out = List(u8).init(a);
    doc.to_html(out.writer(), .{ .join_wide = true }) catch return "";
    const t = out.items.trim();
    return if (t.count("<p>") == 1 and t.starts_with("<p>") and t.ends_with("</p>")) t[3 .. t.len - 4] else t;
}

// basalt 的代码块：照词法包上 <span class=…>；别的语言照平常的写
fn colored(w: io.Writer, c: markdown.Code) !bool {
    if (c.language() not in .{ "basalt", "bsl" }) return false;
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var diags = lexer.Diags{ .a };
    const all = lexer.lex(a, c.text, &diags);
    var at: usize = 0;
    for t, i in all, [0..) {
        const from = t.begin as usize;
        const to = t.end as usize;
        try gap(w, a, c.text[at..from]);
        const s = escaped(a, c.text[from..to]);
        const calls = i + 1 < all.len and all[i + 1].kind == .l_paren and all[i + 1].begin == t.end;
        const kind = if (t.kind == .identifier) (if (calls) "f"
            else if (s[0] >= 'A' and s[0] <= 'Z' or is_plain_type(s)) "t"
            else "")
            else class_of(t.kind);
        if (kind.len == 0) try w.write(s) else try w.print($"<span class={kind}>{s}</span>");
        at = to;
    }
    try gap(w, a, c.text[at..]);
    return true;
}

// 两个记号中间的：空白和注释
fn gap(w: io.Writer, @arena a: mem.Allocator, s: []const u8) !void {
    const i = s.index_of("//") ?? return w.write(s);
    try w.write(s[0..i]);
    const end = i + (s[i..].index_of("\n") ?? s.len - i);
    try w.print($"<span class=c>{escaped(a, s[i..end])}</span>");
    return gap(w, a, s[end..]);
}

fn class_of(k: lexer.Tok) []const u8 {
    const name = #tag_name(k);
    if (name.starts_with("kw_")) return "k";
    return switch (k) {
        .int_lit, .float_lit => "n",
        .char_lit, .string_lit, .ml_string_line, .istring_begin, .istring_text, .istring_end => "s",
        .builtin, .annotation => "a",
        else => "",
    };
}

// i32、f64、usize、bool 这些
fn is_plain_type(s: []const u8) bool {
    if (s in .{ "bool", "void", "type", "usize", "isize", "anyerror", "noreturn", "anyopaque" }) return true;
    return s.len > 1 and s[0] in .{ 'u', 'i', 'f' } and s[1..].all(|c| => c >= '0' and c <= '9');
}
