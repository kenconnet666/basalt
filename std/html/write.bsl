// 从树上取字（text_content 原样、inner_text 照看到的样子）、写回网页（outer_html、inner_html）。都不递归。
import std.core.collections.{List};
import std.core.io;
import std.core.mem;
import std.core.text.ascii;
import .node.{Node};
import .token.{is_space};

/// 里面所有的字接起来，一个字不改（连 <script> 里的）；同浏览器的 textContent
pub fn text_content(n: *const Node, a: mem.Allocator) []const u8 {
    var out = List(u8).init(a);
    if (n.kind in .{ .text, .comment }) out.append_slice(n.data);
    var x = n.first;
    while (x) |t| : (x = t.after(n)) { if (t.kind == .text) out.append_slice(t.data); }
    return out.to_owned_slice();
}

/// 看到的字：连着的空白是一个空格，段落之间空一行，<br>、一块一块的换行，表格一行一行、格子之间是制表符；
/// <script>、<style>、写了 hidden 的不要。同浏览器的 innerText（不算样式表）
pub fn inner_text(n: *const Node, a: mem.Allocator) []const u8 {
    var s = Shown{ .out = List(u8).init(a) };
    var up: ?*const Node = n;
    while (up) |x| : (up = x.parent) { if (keeps_space(x)) s.pre += 1; }
    if (n.kind == .text) s.words(n.data);
    if (keeps_space(n)) s.pre -= 1; // 下面进它时再加
    var x: *const Node = n;
    var down = true;
    while (true) {
        if (down) {
            if (x == n or !is_hidden(x)) {
                s.enter(x);
                if (x.first) |k| { x = k; continue; }
                s.leave(x);
            }
        } else s.leave(x);
        if (x == n) break;
        down = x.next != null;
        x = x.next ?? x.parent.!;
    }
    return s.out.to_owned_slice();
}

const Shown = struct {
    out: List(u8),
    gap: u8 = 0, // 该换几行
    tabs: usize = 0,
    space: bool = false,
    pre: usize = 0,

    fn enter(self: *Shown, n: *const Node) void {
        if (n.kind == .text) return self.words(n.data);
        if (n.kind != .element) return;
        self.gap = #max(self.gap, gap_of(n));
        if (keeps_space(n)) self.pre += 1;
    }

    fn leave(self: *Shown, n: *const Node) void {
        if (n.kind != .element) return;
        if (n.tag == .br) { self.flush(); self.out.push('\n'); return; }
        self.gap = #max(self.gap, gap_of(n));
        if (n.tag in .{ .td, .th } and after_cell(n)) { self.tabs += 1; self.space = false; }
        if (keeps_space(n)) self.pre -= 1;
    }

    fn words(self: *Shown, s: []const u8) void {
        if (self.pre != 0) {
            if (s.len == 0) return;
            self.flush();
            self.out.append_slice(s);
            return;
        }
        var i: usize = 0;
        while (i < s.len) {
            const from = i;
            while (i < s.len and is_space(s[i])) { i += 1; }
            if (i != from) self.space = true;
            const word = i;
            while (i < s.len and !is_space(s[i])) { i += 1; }
            if (i == word) break;
            self.flush();
            self.out.append_slice(s[word..i]);
        }
    }

    fn flush(self: *Shown) void {
        const at_start = self.out.items.len == 0;
        if (self.gap != 0) {
            if (!at_start) {
                const has = self.out.items.len - self.out.items.trim_end("\n").len; // <br> 换过的不再换
                self.out.push_n('\n', self.gap -| has);
            }
            self.tabs = 0;
        } else if (self.tabs != 0) self.out.push_n('\t', self.tabs)
        else if (self.space and !at_start and self.out.items[self.out.items.len - 1] != '\n') self.out.push(' ');
        self.gap = 0;
        self.tabs = 0;
        self.space = false;
    }
};

fn keeps_space(n: *const Node) bool { return n.tag in .{ .pre, .textarea, .listing, .xmp, .plaintext }; }

fn is_hidden(n: *const Node) bool {
    return n.tag in .{ .script, .style, .template, .noscript, .head, .title } or n.kind in .{ .comment, .doctype }
        or (n.kind == .element and n.attr("hidden") != null);
}

fn after_cell(n: *const Node) bool {
    var x = n.next;
    while (x) |k| : (x = k.next) { if (k.tag in .{ .td, .th }) return true; }
    return false;
}

fn gap_of(n: *const Node) u8 {
    return switch (n.tag) {
        .p => 2,
        .address, .article, .aside, .blockquote, .body, .caption, .center, .dd, .details, .dialog, .dir, .div, .dl, .dt,
        .fieldset,
        .figcaption, .figure, .footer, .form, .h1, .h2, .h3, .h4, .h5, .h6, .header, .hgroup, .hr, .html, .legend, .li,
        .listing, .main,
        .menu, .nav, .ol, .optgroup, .option, .pre, .search, .section, .summary, .table, .tbody, .tfoot, .thead, .tr,
        .ul, .xmp => 1,
        else => 0
    };
}

pub const WriteOptions = struct {
    /// <noscript> 里的当一段字写（读的时候开着 scripting 的）
    scripting: bool = false,
    /// 写成 XML（XHTML）：<br/> 自己收尾、写上 xmlns、不许有的字符去掉。放进电子书（EPUB）、Atom 里的要这样
    xml: bool = false,
};

/// 写成网页：n 自己连里面的（整篇文档就是整篇）
pub fn write(w: io.Writer, n: *const Node, opts: WriteOptions = .{}) !void {
    if (n.kind == .document) return write_inside(w, n, opts);
    try open(w, n, opts);
    try write_inside(w, n, opts);
    try close(w, n);
}

/// 只写里面的
pub fn write_inside(w: io.Writer, n: *const Node, opts: WriteOptions = .{}) !void {
    var x = n.first ?? return;
    while (true) {
        try open(w, x, opts);
        if (x.first) |k| { x = k; continue; }
        try close(w, x);
        while (x.next == null) {
            x = x.parent.!;
            if (x == n) return;
            try close(w, x);
        }
        x = x.next;
    }
}

fn open(w: io.Writer, n: *const Node, opts: WriteOptions) !void {
    switch (n.kind) {
        .document => {},
        .text => {
            const tag = if (n.parent) |p| p.tag else .other;
            const raw = !opts.xml
                and (tag in .{ .style, .script, .xmp, .iframe, .noembed, .noframes, .plaintext }
                    or (tag == .noscript and opts.scripting));
            if (raw) try w.write(n.data) else try escaped(w, n.data, false, opts.xml);
        },
        .comment => {
            if (opts.xml and (n.data.contains("--") or n.data.ends_with("-"))) return; // XML 的注释里不能有
            try w.print($"<!--{n.data}-->");
        },
        .doctype => {
            try w.write("<!DOCTYPE ");
            try w.write(n.name);
            const public = n.attr("public");
            const system = n.attr("system");
            if (public) |s| {
                try w.write(" PUBLIC ");
                try quoted(w, s);
            } else if (system != null) try w.write(" SYSTEM");
            if (system) |s| { try w.write(" "); try quoted(w, s); }
            try w.write(">");
        },
        .element => {
            try w.write("<");
            try w.write(n.name);
            if (opts.xml and n.attr("xmlns") == null) if (home_of(n)) |home| try w.print($" xmlns=\"{home}\"");
            for x in n.attrs {
                if (opts.xml and !is_xml_name(x.name)) continue;
                try w.write(" ");
                if (x.space.len != 0) { try w.write(x.space); try w.write(":"); }
                try w.write(x.name);
                try w.write("=\"");
                try escaped(w, x.value, true, opts.xml);
                try w.write("\"");
            }
            try w.write(if (opts.xml and is_void(n)) "/>" else ">");
            if (opts.xml) return;
            // 开头的换行读的时候会丢一个：多写一个
            if (n.tag in .{ .pre, .textarea, .listing })
                if (n.first) |k| if (k.kind == .text and k.data.starts_with("\n")) try w.write("\n");
        },
    }
}

// 写成 XML 时该写上 xmlns 的：最外面的 <html>，网页里的 <svg>、<math>
fn home_of(n: *const Node) ?[]const u8 {
    const outer = if (n.parent) |p| p.space else .html;
    return switch (n.space) {
        .html => if (n.tag == .html) "http://www.w3.org/1999/xhtml" else null,
        .svg => if (outer != .svg) "http://www.w3.org/2000/svg" else null,
        .math => if (outer != .math) "http://www.w3.org/1998/Math/MathML" else null
    };
}

// 写坏的网页里属性能叫 "x" 这样的，XML 里不行
fn is_xml_name(s: []const u8) bool {
    if (s.len == 0 or !(ascii.is_alpha(s[0]) or s[0] == '_' or s[0] >= 0x80)) return false;
    return s.all(|c| => ascii.is_alnum(c) or c in .{ '-', '_', '.' } or c >= 0x80);
}

fn close(w: io.Writer, n: *const Node) !void {
    if (n.kind != .element or is_void(n)) return;
    try w.write("</");
    try w.write(n.name);
    try w.write(">");
}

fn is_void(n: *const Node) bool {
    return n.tag in .{
        .area, .base, .basefont, .bgsound, .br, .col, .embed, .frame, .hr, .img, .input, .keygen, .link, .meta, .param,
        .source, .track, .wbr
    };
}

fn quoted(w: io.Writer, s: []const u8) !void {
    const q = if (s.index_of_byte('"') != null) "'" else "\"";
    try w.write(q);
    try w.write(s);
    try w.write(q);
}

fn escaped(w: io.Writer, s: []const u8, in_attribute: bool, xml: bool) !void {
    var from: usize = 0;
    for c, i in s, [0..) {
        const x: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => if (in_attribute) "&quot;" else continue,
            0xa0 => if (i > 0 and s[i - 1] == 0xc2) (if (xml) "&#160;" else "&nbsp;") else continue, // 不换行的空格看不出来：写成名字
            else => if (xml and c < ' ' and !is_space(c)) "" else continue
        };
        try w.write(s[from..if (c == 0xa0) i - 1 else i]);
        try w.write(x);
        from = i + 1;
    }
    try w.write(s[from..]);
}
