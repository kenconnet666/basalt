//*
std.markdown：把 Markdown 读成一棵树（2026-12-29，自己定的）。照 CommonMark 0.31（官方的例子都对得上），加 GitHub 的表格、删除线、
待办、裸网址、脚注。界面库的 Markdown 组件照树摆元素；要网页的用 to_html。

    var doc = markdown.parse(a, text);
    defer doc.deinit();
    try doc.to_html(w, .{});
    var n = doc.root.first;
    while (n) |x| : (n = x.next) switch (x.what) { .heading => |level| …, .paragraph => …, else => … };   // 里面的从 x.first 起

- 读什么都不会失败：写错的就是普通的字（Markdown 的规矩）；
- 节点上的文字是解好的：\* 是 *，&amp; 是 &；源里的哪几行在 line / last_line（从 1 起，编辑器两边一起滚用）；
- 树、文字都在 doc 自己的一个区里，一起放。原文读完就不用留着；
- 网址原样给：javascript: 这样的要不要点开由用的人掂量，to_html 默认不出（.unsafe 才出，原样的 HTML 也是）。

block.bsl 一行一行搭块，inline.bsl 在每一段里找强调、链接，html.bsl 写出去，entity.bsl 查 &名字;。
结构照 commonmark.js（BSD-2，John MacFarlane）的两遍，表格照 cmark-gfm。没做：LaTeX 公式。
*//
import .block.{Blocks};
import .html;
import std.core.collections;
import std.core.io;
import std.core.mem;
import std.core.random.{Random};

pub import .html.{HtmlOptions, is_dangerous};

pub const Options = struct {
    github: bool = true, // 表格、~~删除线~~、- [x] 待办、裸着写的网址、脚注 [^1]
};

pub const Align = enum { none, left, center, right };

pub const List = struct {
    ordered: bool,
    start: u32 = 1, // 从几开始数
    tight: bool = true, // 各项之间没空行：项里的段落挨着，不隔开
    mark: u8 // - + * . )
};

pub const Code = struct {
    info: []const u8, // ``` 后面写的：zig、js title="x"；缩进的代码是空的
    text: []const u8,

    /// 哪种语言：info 的第一个词
    pub fn language(self: Code) []const u8 {
        return if (self.info.index_of_any(" \t")) |i| self.info[0..i] else self.info;
    }
};

pub const Link = struct { url: []const u8, title: []const u8 };

/// 脚注：number 照头一次用到的先后从 1 起；一条用几次，use 是第几次（从 1 起）
pub const Note = struct { name: []const u8, number: u32, use: u32 = 0 };

pub const What = union(enum) {
    // 块
    document,
    paragraph,
    heading: u8, // 1～6
    quote,
    rule,
    list: List,
    item: ?bool, // 待办：勾没勾；不是待办的是 null
    code: Code,
    html: []const u8,
    table: []const Align, // 里面是一行行 row，头一行是表头
    row,
    cell,
    note: Note, // 脚注的正文：都挪到最后，照 number 排；没用到的不留。use 是一共用了几次
    // 行内
    text: []const u8,
    soft_break, // 源里换了行：当空格
    hard_break, // 行尾两个空格、反斜杠：真的换行
    emph,
    strong,
    strike,
    code_span: []const u8,
    link: Link,
    image: Link, // 里面的字是图看不见时的说明
    html_span: []const u8,
    note_ref: Note, // [^1]

    pub fn is_block(self: What) bool {
        return switch (self) {
            .text, .soft_break, .hard_break, .emph, .strong, .strike, .code_span, .link, .image, .html_span,
            .note_ref => false,
            else => true,
        };
    }
};

pub const Node = struct {
    what: What,
    parent: ?*Node = null,
    first: ?*Node = null,
    last: ?*Node = null,
    prev: ?*Node = null,
    next: ?*Node = null,
    line: u32 = 0,
    last_line: u32 = 0,

    pub fn append(self: *Node, n: *Node) void {
        n.unlink();
        n.parent = self;
        n.prev = self.last;
        if (self.last) |l| l.next = n else self.first = n;
        self.last = n;
    }

    /// 接在 self 后面
    pub fn insert_after(self: *Node, n: *Node) void {
        n.unlink();
        n.parent = self.parent;
        n.prev = self;
        n.next = self.next;
        if (self.next) |x| x.prev = n else if (self.parent) |p| p.last = n;
        self.next = n;
    }

    pub fn unlink(self: *Node) void {
        if (self.prev) |x| x.next = self.next else if (self.parent) |p| p.first = self.next;
        if (self.next) |x| x.prev = self.prev else if (self.parent) |p| p.last = self.prev;
        self.parent = null;
        self.prev = null;
        self.next = null;
    }

    /// 里面的字连起来（标题当锚点、图的说明、搜索用），从 a 分配
    pub fn plain(self: *const Node, a: mem.Allocator) []u8 {
        var out = collections.List(u8).init(a);
        self.collect(&out);
        return out.to_owned_slice();
    }

    fn collect(self: *const Node, out: *collections.List(u8)) void {
        switch (self.what) {
            .text, .code_span => |s| out.append_slice(s),
            .code => |c| out.append_slice(c.text),
            .soft_break, .hard_break => out.push(' '),
            else => {},
        }
        var n = self.first;
        while (n) |x| : (n = x.next) x.collect(out);
    }
};

pub const Document = struct {
    arena: mem.Arena,
    root: *Node,

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
    }

    /// 写成 HTML。原样的 HTML、javascript: 的网址默认不出；自己写的、信得过的给 .{ .unsafe = true }
    pub fn to_html(self: *const Document, w: io.Writer, o: HtmlOptions) !void {
        return html.write(w, self.root, o);
    }
};

pub fn parse(a: mem.Allocator, text: []const u8, o: Options = .{}) Document {
    var d = Document{ .arena = mem.Arena.init(a), .root = undefined };
    var b = Blocks.init(d.arena.allocator(), o);
    d.root = b.read(text);
    return d;
}

// ---------------------------------------------------------------- 测试（官方的例子用 tools/check/commonmark.bsl 对：655 条全对）

import std.core.testing;

test fn shown(md: []const u8, want: []const u8) !void {
    const a = testing.allocator();
    var doc = parse(a, md);
    defer doc.deinit();
    var out = collections.List(u8).init(a);
    defer out.deinit();
    try doc.to_html(out.writer(), .{});
    try #expect(out.items == want);
}

test "块：标题、段落、引用、代码、列表套列表，挨着的和松的" {
    try shown("# One *two*\r\n\r\nText\nmore\n===\n***", "<h1>One <em>two</em></h1>\n<h1>Text\nmore</h1>\n<hr />\n");
    try shown(
        "> quoted\nlazy\n> - x\n\nout",
        "<blockquote>\n<p>quoted\nlazy</p>\n<ul>\n<li>x</li>\n</ul>\n</blockquote>\n<p>out</p>\n"
    );
    try shown(
        "```zig main\nconst a = 1 < 2;\n```\n\n    in",
        "<pre><code class=\"language-zig\">const a = 1 &lt; 2;\n</code></pre>\n<pre><code>in\n</code></pre>\n"
    );
    try shown(
        "- a\n  1. b\n  2. c\n- d", "<ul>\n<li>a\n<ol>\n<li>b</li>\n<li>c</li>\n</ol>\n</li>\n<li>d</li>\n</ul>\n"
    );
    try shown("3) a\n\n4) b", "<ol start=\"3\">\n<li>\n<p>a</p>\n</li>\n<li>\n<p>b</p>\n</li>\n</ol>\n");
}

test "行内：强调、代码、链接、图、实体、换行；别处写的网址" {
    try shown(
        "a **b *c*** ~~d~~ snake_case_name `x  y` \\*no*",
        "<p>a <strong>b <em>c</em></strong> <del>d</del> snake_case_name <code>x  y</code> *no*</p>\n"
    );
    try shown(
        "[a](</x y> \"t\") ![p *q*](i.png) [see][Ref One]\n\n[ref  one]: /r",
        "<p><a href=\"/x%20y\" title=\"t\">a</a> <img src=\"i.png\" alt=\"p q\" /> <a href=\"/r\">see</a></p>\n"
    );
    try shown("&copy; &nope; 1  \n2\\\n3", "<p>© &amp;nope; 1<br />\n2<br />\n3</p>\n");
    try shown(
        "www.a.com/b_c_d, (https://x.y/z) me@b.co. <http://q.r>",
        "<p><a href=\"http://www.a.com/b_c_d\">www.a.com/b_c_d</a>, (<a href=\"https://x.y/z\">https://x.y/z</a>) <a href=\"mailto:me@b.co\">me@b.co</a>. <a href=\"http://q.r\">http://q.r</a></p>\n"
    );
}

test "表格、待办、脚注" {
    try shown(
        "| a | b |\n|:-:|--|\n| `x\\|y` | **z** | more |\n| 1\n\nend",
        "<table>\n<thead>\n<tr>\n<th align=\"center\">a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td align=\"center\"><code>x|y</code></td>\n<td><strong>z</strong></td>\n</tr>\n<tr>\n<td align=\"center\">1</td>\n<td></td>\n</tr>\n</tbody>\n</table>\n<p>end</p>\n"
    );
    const a = testing.allocator();
    var doc = parse(a, "- [x] done\n- [ ] not\n- plain\n\nSee[^n]![^n]\n\n[^n]: Here.\n[^m]: never used");
    defer doc.deinit();
    const list = doc.root.first.!;
    try #expect(list.first.!.what.item == true
        and list.first.!.next.!.what.item == false
        and list.last.!.what.item == null);
    const note = doc.root.last.!;
    try #expect(note.what.note.name == "n"
        and note.what.note.number == 1
        and note.what.note.use == 2
        and note.prev == list.next);
}

test "哪几行、纯文字；信不过的不出" {
    const a = testing.allocator();
    var doc = parse(a, "# T `c`\n\npara\ntwo\n\n- x\n\n  y\n");
    defer doc.deinit();
    const p = doc.root.first.!.next.!;
    try #expect(p.line == 3 and p.last_line == 4 and p.next.!.line == 6 and p.next.!.last_line == 8);
    const t = doc.root.first.!.plain(a);
    defer mem.free(a, t);
    try #expect(t == "T c");
    try shown(
        "<b>x</b> [y](javascript:alert(1)) ![z](data:text/html,1)",
        "<p><!-- raw HTML omitted -->x<!-- raw HTML omitted --> <a href=\"\">y</a> <img src=\"\" alt=\"z\" /></p>\n"
    );
}

test "乱七八糟的：不崩、不越界；套得很深也很快" {
    const a = testing.allocator();
    var r = Random.init(9);
    const bits = "*_~`[](){}<>!#-+=|\\ \n\t&;:1a.\"'\r^é中";
    var text = collections.List(u8).init(a);
    defer text.deinit();
    for _ in [0 as u32 .. 400) {
        text.clear();
        for _ in [0 as u32 .. 300) { text.push(bits[r.below(bits.len as u32) as usize]); }
        var doc = parse(a, text.items);
        defer doc.deinit();
        var sink = io.Sink{};
        try doc.to_html(sink.writer(), .{ .unsafe = true });
    }
    for s in [_][]const u8{ "[", "*a ", "> ", "![", "_a*", "`", "<", "- ", "[a](", "**x", "~~~ " } {
        const deep = s.repeat(a, 3000);
        defer mem.free(a, deep);
        var doc = parse(a, deep);
        doc.deinit();
    }
}
