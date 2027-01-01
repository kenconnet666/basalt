// 语法树写成 HTML：换行的地方照 CommonMark 官方例子的写法（段落、标题各占一行）
import .index.{Align, Code, Node, Note, Slugs};
import std.core.io;
import std.core.mem;
import std.core.text.ascii;

pub const HtmlOptions = struct {
    unsafe: bool = false, // 原样的 HTML、javascript: 这样的网址也出。别人写的不要开
    heading_ids: bool = false, // 标题上写 id（见 Slugs）：能链到 #标题
    code: ?Fn(io.Writer, Code) !bool = null, // 自己写代码块里面的字（上色）；返回 false 是照平常的写
    join_wide: bool = false, // 源里换行的两边都是中文：直接接上（浏览器会显示成一个空格）
    soft_break: []const u8 = "\n", // 源里换行的地方出什么：<br /> 是换到哪里就断在哪里
};

pub fn write(w: io.Writer, root: *const Node, o: HtmlOptions) !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var out = Out{ .w, .o, .a = arena.allocator(), .slugs = Slugs.init(arena.allocator()) };
    try out.inside(root);
    if (root.last) |n| if (n.what == .note) try out.put("</ol>\n</section>\n");
}

const Out = struct {
    w: io.Writer,
    o: HtmlOptions,
    a: mem.Allocator, // 写这一趟用的
    slugs: Slugs,
    fresh: bool = true, // 在一行的开头

    fn put(self: *Out, s: []const u8) !void {
        if (s.len == 0) return;
        try self.w.write(s);
        self.fresh = s[^1] == '\n';
    }

    fn line(self: *Out) !void { if (!self.fresh) try self.put("\n"); }

    fn inside(self: *Out, n: *const Node) !void {
        var x = n.first;
        while (x) |y| : (x = y.next) try self.node(y);
    }

    fn around(self: *Out, n: *const Node, open: []const u8, close: []const u8) !void {
        try self.put(open);
        try self.inside(n);
        try self.put(close);
    }

    fn block(self: *Out, n: *const Node, open: []const u8, close: []const u8) !void {
        try self.line();
        try self.put(open);
        try self.line();
        try self.inside(n);
        try self.line();
        try self.put(close);
        try self.line();
    }

    fn node(self: *Out, n: *const Node) !void {
        switch (n.what) {
            .document => try self.inside(n),
            .paragraph => {
                if (is_tight(n)) return self.inside(n);
                try self.line();
                try self.around(n, "<p>", "</p>");
                try self.line();
            },
            .heading => |level| {
                try self.line();
                try self.w.print($"<h{level}");
                if (self.o.heading_ids) {
                    try self.put(" id=\"");
                    try self.escaped(self.slugs.take(n.plain(self.a)));
                    try self.put("\"");
                }
                try self.put(">");
                try self.inside(n);
                try self.w.print($"</h{level}>");
                try self.line();
            },
            .quote => try self.block(n, "<blockquote>", "</blockquote>"),
            .rule => {
                try self.line();
                try self.put("<hr />\n");
            },
            .list => |l| {
                try self.line();
                if (l.ordered and l.start != 1) {
                    try self.w.print($"<ol start=\"{l.start}\">\n");
                    self.fresh = true;
                } else try self.put(if (l.ordered) "<ol>\n" else "<ul>\n");
                try self.inside(n);
                try self.line();
                try self.put(if (l.ordered) "</ol>\n" else "</ul>\n");
            },
            .item => |done| {
                try self.put("<li>");
                if (done) |yes| try self.put(if (yes) "<input checked=\"\" disabled=\"\" type=\"checkbox\" /> "
                    else "<input disabled=\"\" type=\"checkbox\" /> ");
                try self.inside(n);
                try self.put("</li>\n");
            },
            .code => |c| {
                try self.line();
                try self.put("<pre><code");
                if (c.language().len != 0) {
                    try self.put(" class=\"language-");
                    try self.escaped(c.language());
                    try self.put("\"");
                }
                try self.put(">");
                const done = if (self.o.code) |f| try f(self.w, c) else false;
                if (!done) try self.escaped(c.text);
                try self.put("</code></pre>\n");
            },
            .html => |s| {
                try self.line();
                try self.put(if (self.o.unsafe) s else "<!-- raw HTML omitted -->");
                try self.line();
            },
            .table => |aligns| try self.table(n, aligns),
            .row, .cell => try self.inside(n),
            .note => |x| {
                try self.line();
                if (x.number == 1) try self.put("<section class=\"footnotes\" data-footnotes=\"\">\n<ol>\n");
                try self.put("<li id=\"fn-");
                try self.url(x.name);
                try self.put("\">\n");
                // 回去的箭头接在最后一段里
                const last = if (n.last) |l| if (l.what == .paragraph) l else null else null;
                var y = n.first;
                while (y) |z| : (y = z.next) {
                    if (z != last) {
                        try self.node(z);
                        continue;
                    }
                    try self.line();
                    try self.around(z, "<p>", " ");
                    try self.backs(x);
                    try self.put("</p>\n");
                }
                if (last == null) try self.backs(x);
                try self.line();
                try self.put("</li>\n");
            },
            .note_ref => |x| {
                try self.put("<sup class=\"footnote-ref\"><a href=\"#fn-");
                try self.url(x.name);
                try self.put("\" id=\"fnref-");
                try self.url(x.name);
                if (x.use > 1) try self.w.print($"-{x.use}");
                try self.w.print($"\" data-footnote-ref=\"\">{x.number}</a></sup>");
                self.fresh = false;
            },
            .text => |s| try self.escaped(s),
            .soft_break => if (!self.o.join_wide or !n.joins_wide()) try self.put(self.o.soft_break),
            .hard_break => try self.put("<br />\n"),
            .emph => try self.around(n, "<em>", "</em>"),
            .strong => try self.around(n, "<strong>", "</strong>"),
            .strike => try self.around(n, "<del>", "</del>"),
            .code_span => |s| {
                try self.put("<code>");
                try self.escaped(s);
                try self.put("</code>");
            },
            .link => |l| {
                try self.put("<a href=\"");
                try self.url(l.url);
                try self.title(l.title);
                try self.around(n, "\">", "</a>");
            },
            .image => |l| {
                try self.put("<img src=\"");
                try self.url(l.url);
                try self.put("\" alt=\"");
                try self.words(n);
                try self.title(l.title);
                try self.put("\" />");
            },
            .html_span => |s| try self.put(if (self.o.unsafe) s else "<!-- raw HTML omitted -->"),
        }
    }

    // 从脚注回到用它的地方，用了几次给几个
    fn backs(self: *Out, x: Note) !void {
        for i in [1 as u32 .. x.use + 1) {
            if (i > 1) try self.put(" ");
            try self.put("<a href=\"#fnref-");
            try self.url(x.name);
            if (i > 1) try self.w.print($"-{i}");
            try self.w.print($"\" class=\"footnote-backref\" data-footnote-backref=\"\" data-footnote-backref-idx=\"{x.number}{if (i > 1) $"-{i}" else ""}\" aria-label=\"Back to reference {x.number}{if (i > 1) $"-{i}" else ""}\">↩");
            if (i > 1) try self.w.print($"<sup class=\"footnote-ref\">{i}</sup>");
            try self.put("</a>");
        }
    }

    fn title(self: *Out, s: []const u8) !void {
        if (s.len == 0) return;
        try self.put("\" title=\"");
        try self.escaped(s);
    }

    // 图的说明：里面只留字
    fn words(self: *Out, n: *const Node) !void {
        var x = n.first;
        while (x) |y| : (x = y.next) {
            switch (y.what) {
                .text, .code_span => |s| try self.escaped(s),
                .soft_break, .hard_break => try self.put("\n"),
                else => try self.words(y),
            }
        }
    }

    fn table(self: *Out, n: *const Node, aligns: []const Align) !void {
        try self.line();
        try self.put("<table>\n<thead>\n");
        var r = n.first;
        while (r) |row| : (r = row.next) {
            const head = row == n.first;
            if (row.prev == n.first) try self.put("<tbody>\n");
            try self.put("<tr>\n");
            var c = row.first;
            for x in aligns {
                const cell = c ?? break;
                try self.put(if (head) "<th" else "<td");
                if (x != .none) try self.w.print($" align=\"{x}\"");
                try self.around(cell, ">", if (head) "</th>\n" else "</td>\n");
                c = cell.next;
            }
            try self.put("</tr>\n");
            if (head) try self.put("</thead>\n");
        }
        try self.put(if (n.first == n.last) "</table>\n" else "</tbody>\n</table>\n");
    }

    fn escaped(self: *Out, s: []const u8) !void {
        var from: usize = 0;
        for c, i in s, [0..) {
            const x: []const u8 = switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                else => continue
            };
            try self.put(s[from..i]);
            try self.put(x);
            from = i + 1;
        }
        try self.put(s[from..]);
    }

    // 网址里不能直接写的字节写成 %XX；已经写成 %XX 的不动
    fn url(self: *Out, s: []const u8) !void {
        if (!self.o.unsafe and is_dangerous(s)) return;
        for c, i in s, [0..) {
            const coded = c == '%' and i + 2 < s.len and ascii.is_hex(s[i + 1]) and ascii.is_hex(s[i + 2]);
            if (c == '&') try self.put("&amp;")
            else if (coded or ascii.is_alnum(c) or c in ";/?:@=+$,-_.!~*'()#") try self.put(s[i .. i + 1])
            else try self.w.print($"%{c:02X}");
        }
    }
};

/// 点了会跑程序的网址：javascript:、vbscript:、file:、data:（图除外）
pub fn is_dangerous(s: []const u8) bool {
    const t = s.trim();
    const colon = t.index_of(":") ?? return false;
    const scheme = t[0..colon];
    for x in [_][]const u8{ "javascript", "vbscript", "file" } { if (ascii.eql_ignore_case(scheme, x)) return true; }
    if (!ascii.eql_ignore_case(scheme, "data")) return false;
    const kind = t[colon + 1 ..];
    const images = [_][]const u8{ "image/png", "image/gif", "image/jpeg", "image/webp" };
    return !images.any(|x| => kind.starts_with(x));
}

// 挨着的列表里的段落不套 <p>
fn is_tight(n: *const Node) bool {
    const item = n.parent ?? return false;
    const list = item.parent ?? return false;
    return if (list.what is .list l) l.tight else false;
}
