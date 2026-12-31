// 网页的树：一篇、一个元素、一段字、一条注释都是 Node，父子兄弟用指针连着。整棵树在一个区域分配器上，一起放。
// 走树都不递归：写坏的网页能套几百层。
import std.core.collections.{List};
import std.core.fmt;
import std.core.io;
import std.core.num;
import std.core.mem;
import std.core.text.ascii;
import .select.{All, Selector, mistake, problem};
import .token.{Attr};
import .write;

pub const Kind = enum { document, element, text, comment, doctype };

/// 元素是网页的，还是写在 <svg>、<math> 里的
pub const Space = enum { html, svg, math };

/// 造树时认得的标签；别的（自己起名的、svg 里的）是 .other，名字在 Node.name 里
pub const Tag = enum(u8) {
    other,
    a, address, applet, area, article, aside, b, base, basefont, bgsound, big, blockquote, body, br, button,
    caption, center, code, col, colgroup, dd, details, dialog, dir, div, dl, dt, em, embed, fieldset,
    figcaption, figure, font, footer, form, frame, frameset, h1, h2, h3, h4, h5, h6, head, header, hgroup, hr,
    html, i, iframe, image, img, input, keygen, legend, li, link, listing, main, malignmark, marquee, math, menu, meta,
    mglyph, nav, nobr, noembed, noframes, noscript, object, ol, optgroup, option, p, param, plaintext, pre, rb,
    rp, rt, rtc, ruby, s, script, search, section, select, small, source, span, strike, strong, style, sub,
    summary, sup, svg, table, tbody, td, template, textarea, tfoot, th, thead, title, tr, track, tt, u, ul,
    `var`, wbr, xmp,

    /// 小写的名字是哪个
    pub fn of(name: []const u8) Tag {
        var i = spot(name);
        while (slots[i] != 0) : (i = (i + 1) % slots.len) {
            const t = slots[i] as Tag;
            if (#tag_name(t) == name) return t;
        }
        return .other;
    }
};

const slots: [512]u8 = comptime table();

fn table() [512]u8 {
    var out = #splat([512]u8, 0);
    for f in #fields(Tag) {
        if (f.name == "other") continue;
        var i = spot(f.name);
        while (out[i] != 0) { i = (i + 1) % out.len; }
        out[i] = f.value as u8;
    }
    return out;
}

fn spot(name: []const u8) usize {
    if (name.len == 0) return 0;
    const n = name.len;
    return (name[0] as usize * 31 + name[n - 1] as usize * 7 + name[n / 2] as usize * 131 + n * 57) % 512;
}

pub const Node = struct {
    kind: Kind,
    tag: Tag = .other,
    space: Space = .html,
    name: []const u8 = "", // 元素、<!DOCTYPE 的名字，小写（svg 里的照 linearGradient 这样）
    data: []const u8 = "", // 字、注释
    attrs: []Attr = &.{}, // <!DOCTYPE 的是 public、system
    parent: ?*Node = null,
    first: ?*Node = null,
    last: ?*Node = null,
    prev: ?*Node = null,
    next: ?*Node = null,

    // ---------------------------------------------------------------- 找

    /// 里面头一个对得上的：doc.find("article h1")。照 CSS 选择器写，写错了编译时就报；外面来的选择器用 html.Selector.parse
    @also_called("query_selector", "select_one", "select_first", "find_first", "get_element_by_id")
    pub fn find(self: *const Node, @checked(mistake) css: []const u8) ?*Node {
        var it = self.all(css);
        return it.next();
    }

    /// 里面所有对得上的，照文档的先后：for a in doc.all("nav a[href]") { … }
    @also_called(
        "query_selector_all", "select", "find_all", "query_all", "get_elements_by_tag_name",
        "get_elements_by_class_name"
    )
    pub fn all(self: *const Node, @checked(mistake) css: []const u8) All { return ready(css).all(self); }

    /// 自己对不对得上
    pub fn matches(self: *const Node, @checked(mistake) css: []const u8) bool { return ready(css).matches(self); }

    /// 从自己起往外，头一个对得上的：a.closest("tr")
    pub fn closest(self: *Node, @checked(mistake) css: []const u8) ?*Node {
        const sel = ready(css);
        var x: ?*Node = self;
        while (x) |n| : (x = n.parent) { if (sel.matches(n)) return n; }
        return null;
    }

    /// 一层的元素（跳过字和注释）：for li in list.children() { … }
    pub fn children(self: *const Node) Children { return .{ .at = self.first }; }

    // ---------------------------------------------------------------- 属性和字

    /// 属性的值；没写是 null，写了没有值（<input disabled>）是 ""
    @also_called("get_attribute", "get", "attribute")
    pub fn attr(self: *const Node, name: []const u8) ?[]const u8 {
        const i = self.index_of(name) ?? return null;
        return self.attrs[i].value;
    }

    fn index_of(self: *const Node, name: []const u8) ?usize {
        for x, i in self.attrs, [0..) {
            if (ascii.eql_ignore_case(x.name, name)) return i;
            if (x.space.len != 0
                    and name.len == x.space.len + 1 + x.name.len
                    and name.starts_with(x.space)
                    and name.ends_with(x.name))
                return i;
        }
        return null;
    }

    /// 改属性，没有就加上
    @also_called("set_attribute", "put_attr")
    pub fn set_attr(self: *Node, @arena a: mem.Allocator, name: []const u8, value: []const u8) void {
        if (self.index_of(name)) |i| { self.attrs[i].value = value; return; }
        var all = List(Attr).from(a, self.attrs);
        all.push(.{ .name, .value });
        self.attrs = all.items;
    }

    @also_called("remove_attribute", "delete_attr")
    pub fn remove_attr(self: *Node, name: []const u8) void {
        const i = self.index_of(name) ?? return;
        mem.move(self.attrs[i .. self.attrs.len - 1], self.attrs[i + 1 ..]);
        self.attrs = self.attrs[0 .. self.attrs.len - 1];
    }

    /// class 里有没有这个词
    pub fn has_class(self: *const Node, name: []const u8) bool {
        var it = (self.attr("class") ?? "").split_whitespace();
        while (it.next()) |x| { if (x == name) return true; }
        return false;
    }

    /// 看到的字（空白收拾过、段落分行，没有脚本）：抓网页取标题、正文用它
    @also_called("text", "get_text", "strip_text", "visible_text", "string")
    pub fn inner_text(self: *const Node, a: mem.Allocator) []const u8 { return write.inner_text(self, a); }

    /// 表格（<table>，或者只是它的 <tbody>）读成一行行、一格格的字，表头那行也在里面。跨行跨列的格子，它占的每一处都是
    /// 同样的字；行和行可能不一样长。对着字段读成结构体的先写成 CSV：csv.parse(Order, a, …)
    ///     for row in page.find("#orders").!.table(a)[1..] { io.println($"{row[0]} {row[2]}"); }
    @also_called("read_html", "read_table", "rows", "cells", "table_rows")
    pub fn table(self: *const Node, @arena a: mem.Allocator) []const []const []const u8 {
        const Above = struct { text: []const u8 = "", rows: usize = 0 }; // 上面伸下来的格子：还要占几行
        var out = List([]const []const u8).init(a);
        var above = List(Above).init(a);
        var total: usize = 0;
        var part: ?*const Node = null; // 跨行不出它那一段（thead、tbody）
        var x = self.first;
        while (x) |n| {
            const inside = n.kind == .element and n.tag in .{ .thead, .tbody, .tfoot };
            const next = if (inside and n.first != null) n.first else n.after_all(self);
            if (n.kind != .element or n.tag != .tr) { x = if (inside) next else n.after_all(self); continue; }
            x = next;
            if (n.parent != part) { above.clear(); part = n.parent; }
            var row = List([]const u8).init(a);
            var cells = n.children();
            while (true) {
                const cell = cells.next();
                while (row.items.len < above.items.len) { // 先放上面伸下来的
                    const up = &above.items[row.items.len];
                    if (up.rows == 0) {
                        if (cell != null) break; // 空位，放这一格
                        if (!above.items[row.items.len..].any(|k| => k.rows != 0)) break;
                        row.push("");
                        continue;
                    }
                    up.rows -= 1;
                    row.push(up.text);
                }
                const c = cell ?? break;
                if (c.tag != .td and c.tag != .th) continue;
                const words = c.inner_text(a);
                const tall = c.span("rowspan", 65534);
                const wide = if (total < most_cells) #max(c.span("colspan", 1000), 1) else 1;
                for _ in [0..wide) {
                    if (row.items.len == above.items.len) above.push(.{});
                    above.items[row.items.len] = .{
                        .text = words,
                        .rows = if (tall == 0) num.max_of(usize) else tall - 1
                    }; // 0：到这一段的末尾
                    row.push(words);
                }
            }
            total += row.items.len;
            out.push(row.items);
        }
        return out.items;
    }

    fn span(self: *const Node, name: []const u8, most: usize) usize {
        const s = (self.attr(name) ?? return 1).trim();
        return #min(fmt.parse_int(usize, s) catch return 1, most);
    }

    /// 里面所有的字原样接起来
    pub fn text_content(self: *const Node, a: mem.Allocator) []const u8 { return write.text_content(self, a); }

    /// 写成网页，连自己
    @also_called("to_html", "to_text", "render", "serialize", "html")
    pub fn outer_html(self: *const Node, a: mem.Allocator, opts: write.WriteOptions = .{}) []const u8 {
        var out = List(u8).init(a);
        write.write(out.writer(), self, opts) catch {}; // 写进内存，不会失败
        return out.to_owned_slice();
    }

    /// 写成网页，只要里面的
    pub fn inner_html(self: *const Node, a: mem.Allocator, opts: write.WriteOptions = .{}) []const u8 {
        var out = List(u8).init(a);
        write.write_inside(out.writer(), self, opts) catch {};
        return out.to_owned_slice();
    }

    pub fn format(self: *const Node, w: io.Writer) !void { return write.write(w, self); }

    // ---------------------------------------------------------------- 改树

    /// 把 child 接在最后。它原来在别处的话先摘下来
    @also_called("append_child", "add", "push")
    pub fn append(self: *Node, child: *Node) void { self.insert(child, null); }

    /// 把 child 放到 before 前面（before 是 self 的孩子；null：放最后）
    @also_called("insert_before")
    pub fn insert(self: *Node, child: *Node, before: ?*Node) void {
        child.remove();
        const prev = if (before) |b| b.prev else self.last;
        child.parent = self;
        child.prev = prev;
        child.next = before;
        if (prev) |p| p.next = child else self.first = child;
        if (before) |b| b.prev = child else self.last = child;
    }

    /// 从树上摘下来（它底下的跟着走）
    @also_called("detach", "unlink", "delete")
    pub fn remove(self: *Node) void {
        const parent = self.parent ?? return;
        if (self.prev) |p| p.next = self.next else parent.first = self.next;
        if (self.next) |n| n.prev = self.prev else parent.last = self.prev;
        self.parent = null;
        self.prev = null;
        self.next = null;
    }

    // 照这个再造一个空的（名字、属性一样）
    pub fn twin(self: *const Node, @arena a: mem.Allocator) *Node {
        return mem.new(a, Node{
            .kind = self.kind,
            .tag = self.tag,
            .space = self.space,
            .name = self.name,
            .attrs = self.attrs
        });
    }

    /// 照文档的先后下一个：先孩子、再弟弟、再往上找；出了 inside 就是 null
    pub fn after(self: *const Node, inside: *const Node) ?*Node { return self.first ?? self.after_all(inside); }

    /// 跳过 self 底下的，下一个
    pub fn after_all(self: *const Node, inside: *const Node) ?*Node {
        var x = self;
        while (x != inside) {
            if (x.next) |n| return n;
            x = x.parent ?? return null;
        }
        return null;
    }

    /// 里面对得上的全摘掉：doc.remove_all("script, style, .ad")
    pub fn remove_all(self: *Node, @checked(mistake) css: []const u8) void {
        const sel = ready(css);
        var x = self.first;
        while (x) |n| {
            const gone = n.kind == .element and sel.matches(n);
            x = if (gone) n.after_all(self) else n.after(self);
            if (gone) n.remove();
        }
    }

    /// 里面换成一段字
    pub fn set_text(self: *Node, @arena a: mem.Allocator, s: []const u8) void {
        while (self.first) |k| { k.remove(); }
        self.append(mem.new(a, Node{ .kind = .text, .data = s }));
    }
};

const most_cells = 4 << 20; // 一张表读到这么多格以后不再照 colspan 摊开：几个字节的 colspan=1000 能撑爆内存

fn ready(css: []const u8) Selector {
    return Selector.parse(css) catch {
        const why = problem(css).!;
        #panic($"html: the selector '{css}' is wrong at byte {why.at}: {why.what} (for one that comes from outside: try html.Selector.parse(s))");
    };
}

pub const Children = struct {
    at: ?*Node,

    pub fn next(self: *Children) ?*Node {
        while (self.at) |n| {
            self.at = n.next;
            if (n.kind == .element) return n;
        }
        return null;
    }

    pub fn first(self: Children) ?*Node { var x = self; return x.next(); }
};
