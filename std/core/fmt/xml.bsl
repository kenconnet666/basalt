//*
XML 1.0：读成一棵树、边算边写。RSS、SVG、Office 文档里的那些。

    const root = try xml.parse(a, text);                    // a 给区的分配器：树和字都从它要（抄了一份，不借 text）
    for item in root.all("item") {                          // 里面任何一层的，照文档的次序
        io.println($"{item.text_of("title") ?? "?"}  {(item.child("link") ?? continue).text}");
    }
    root.text_of("channel/title")                           // 一层层往下的
    link.attr("href")

名字照写的比，带前缀的连前缀（media:title）；不管前缀的用 local_name()，命名空间的网址是 namespace()。
元素里面只有元素和缩进时，缩进的空白不留；字和元素混着的（<p>一<b>二</b>三</p>）照原样留着，次序在 kids 里。

    var out = xml.Out.init(a, w, .{ .indent = 2 });         // 边算边写；名字、属性里该转义的都转
    defer out.deinit();
    try out.open("rss", .{ .version = "2.0" });
    try out.leaf("title", .{}, "Q & A");
    try out.finish();                                       // 没关的都关上

DTD 里声明的实体认（展开有上限），外面的文件一概不读（没有 XXE）；DTD 的别的规矩不查。
编码：UTF-8、UTF-16（有 BOM 的）、头一行写明了的（GBK、windows-1251……，std.core.text.charset 认的都行）。
*//

import std.core.collections.{HashMap, List, RawList};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text;
import std.core.text.charset;
import std.core.text.ascii;

pub const Options = struct {
    /// 没声明的实体（&nbsp;）是什么字；给 null 的照样是错误。网页那些名字（XHTML、EPUB）：.entity = html.entity
    entity: ?Fn([]const u8) ?[]const u8 = null,
    /// 只有缩进的空白也留着
    keep_spaces: bool = false,
};

/// 哪里不对。直接打：$"{d}" 是 "line 3, column 8: …"
pub const Diagnostic = struct {
    line: u32 = 0,
    column: u32 = 0,
    buf: [240]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 { return self.buf[0..self.len]; }

    pub fn format(self: *const Diagnostic, w: io.Writer) !void {
        try w.print($"line {self.line}, column {self.column}: {self.message()}");
    }

    fn set(self: *Diagnostic, source: []const u8, at: usize, why: []const u8) void {
        const before = source[0..#min(at, source.len)];
        self.line = before.count("\n") as u32 + 1;
        const from = if (before.last_index_of("\n")) |i| i + 1 else 0;
        self.column = text.count(before[from..]) as u32 + 1;
        const n = text.clip(why, self.buf.len).len;
        mem.copy(&self.buf, why[0..n]);
        self.len = n;
    }
};

pub const Attr = struct { name: []const u8, value: []const u8 };

/// 元素里面的一样
pub const Kid = union(enum) {
    node: *Node,
    text: []const u8,
    comment: []const u8,
    instruction: struct { target: []const u8, text: []const u8 },
};

/// 一个元素
pub const Node = struct {
    name: []const u8, // 照写的，带前缀
    attrs: []const Attr = &.{},
    kids: []const Kid = &.{},
    text: []const u8 = "", // 直接写在里面的字，几段的接在一起；里层元素的不算（连里层的是 inner_text）
    parent: ?*Node = null,
    place: u32 = 0, // 是 parent.kids 里的第几个
    at: usize = 0, // 在原文第几个字节（说错在哪一行用）

    @also_called("get", "attribute", "get_attribute")
    pub fn attr(self: *const Node, name: []const u8) ?[]const u8 {
        for x in self.attrs { if (x.name == name) return x.value; }
        return null;
    }

    /// 头一个叫 name 的孩子；"channel/title" 是一层层往下
    @also_called("first", "find", "element", "select_single_node")
    pub fn child(self: *const Node, name: []const u8) ?*Node {
        const slash = name.index_of_byte('/') ?? name.len;
        for k in self.kids {
            const n = if (k is .node x) x else continue;
            if (n.name != name[0..slash]) continue;
            if (slash == name.len) return n;
            if (n.child(name[slash + 1 ..])) |found| return found;
        }
        return null;
    }

    /// 叫 name 的孩子，一个个给；不写名字是每一个元素
    @also_called("elements", "child_nodes", "find_all")
    pub fn children(self: *const Node, name: []const u8 = "") Children {
        return .{ .rest = self.kids, .name };
    }

    /// 里面任何一层叫 name 的，照文档的次序；不写名字是每一个
    @also_called("descendants", "get_elements_by_tag_name", "iter", "walk")
    pub fn all(self: *const Node, name: []const u8 = "") All {
        return .{ .top = self, .at = self, .name };
    }

    /// 头一个叫 name 的孩子（或者一层层往下的）里的字，去掉两头的空白；没有这个孩子是 null
    @also_called("find_text", "child_text", "element_text", "value_of")
    pub fn text_of(self: *const Node, name: []const u8) ?[]const u8 {
        return (self.child(name) ?? return null).text.trim();
    }

    /// 连里层的字，照次序接在一起
    @also_called("text_content", "itertext", "string_value")
    pub fn inner_text(self: *const Node, a: mem.Allocator) []const u8 {
        var out = List(u8).init(a);
        self.gather(&out);
        return out.to_owned_slice();
    }

    fn gather(self: *const Node, out: *List(u8)) void {
        for k in self.kids {
            switch (k) {
                .text => |s| out.append_slice(s),
                .node => |n| n.gather(out),
                else => {},
            }
        }
    }

    /// 去掉前缀的名字：media:title 是 title
    pub fn local_name(self: *const Node) []const u8 {
        const i = self.name.index_of_byte(':') ?? return self.name;
        return self.name[i + 1 ..];
    }

    /// 它的命名空间的网址（自己或者外层的 xmlns、xmlns:前缀 写的）；没有是 null
    @also_called("namespace_uri", "xmlns")
    pub fn namespace(self: *const Node) ?[]const u8 {
        const prefix = self.name[0 .. self.name.index_of_byte(':') ?? 0];
        if (prefix == "xml") return "http://www.w3.org/XML/1998/namespace";
        var at: ?*const Node = self;
        while (at) |n| : (at = n.parent) {
            for x in n.attrs {
                const own = if (prefix.len == 0) x.name == "xmlns" else x.name.strip_prefix("xmlns:") == prefix;
                if (own) return if (x.value.len == 0) null else x.value;
            }
        }
        return null;
    }
};

pub const Children = struct {
    rest: []const Kid,
    name: []const u8,

    /// 头一个（不用先放进变量）
    pub fn first(self: Children) ?*Node { var x = self; return x.next(); }

    pub fn next(self: *Children) ?*Node {
        while (self.rest.len != 0) {
            const k = self.rest[0];
            self.rest = self.rest[1..];
            if (k is .node n) if (self.name.len == 0 or n.name == self.name) return n;
        }
        return null;
    }
};

pub const All = struct {
    top: *const Node,
    at: *const Node,
    name: []const u8,

    /// 头一个（不用先放进变量）：root.all("title").first()
    pub fn first(self: All) ?*const Node { var x = self; return x.next(); }

    pub fn next(self: *All) ?*const Node {
        while (true) {
            self.at = after(self.at, self.top) ?? return null;
            if (self.name.len == 0 or self.at.name == self.name) return self.at;
        }
    }

    // 文档次序里 n 的下一个元素：头一个孩子，没有就是后面的兄弟、外层的后面的兄弟
    fn after(n: *const Node, top: *const Node) ?*const Node {
        for k in n.kids { if (k is .node x) return x; }
        var at = n;
        while (at != top) {
            const up = at.parent ?? return null;
            for k in up.kids[at.place as usize + 1 ..] { if (k is .node x) return x; }
            at = up;
        }
        return null;
    }
};

/// 读一整份，给最外面的那个元素。写错的是 error.bad_xml，附着在哪一行、为什么（main 带着它退出就打出来）
pub fn parse(@arena a: mem.Allocator, source: []const u8, opts: Options = .{}) !*Node {
    var d = Diagnostic{};
    return parse_diag(a, source, opts, &d) catch |e| {
        errdefer attach(&d);
        return e;
    };
}

fn attach(d: *const Diagnostic) void {
    var buf: [300]u8 = undefined;
    const why = fmt.buf_print(&buf, $"{d}") catch "bad XML";
    bs_error_about(why.ptr, why.len);
}

extern fn bs_error_about(text: [*]const u8, n: usize) void; // std.diag 的 error_about（这里在它下面，不依赖它）

/// 同 parse，错在哪放进 diag
pub fn parse_diag(@arena a: mem.Allocator, source: []const u8, opts: Options, diag: ?*Diagnostic) !*Node {
    var r = Reader{ .a, .s = "", .opts, .diag, .buf = .init(a) };
    r.s = try r.decoded(source);
    r.whole = r.s;
    return r.document();
}

/// 一大份的一块块读：每次给下一个叫 name 的元素，连它里面的，到下一次 next 为止有效；读过的不留，几百 MB 的也只占一块的内存。
/// 外面几层只剩 parent 上的名字和属性；套在里面的同名元素算在外面那个里
///     var it = xml.Each.init(a, source, "item");
///     defer it.deinit();
///     while (try it.next()) |x| { … x.text_of("title") … }
@also_called("iterparse", "PullParser", "Stream", "StreamReader", "Walker")
pub const Each = struct {
    r: Reader,
    name: []const u8,
    source: []const u8,
    keep: *mem.Arena, // 一直要用的：开着的几层、实体
    begun: bool = false,
    said: ?Diagnostic = null, // 没给 diag 的：错在哪记在这里，附着在错误上

    pub fn init(
        a: mem.Allocator,
        source: []const u8,
        name: []const u8,
        opts: Options = .{},
        diag: ?*Diagnostic = null
    ) Each {
        const keep = mem.new(a, mem.Arena.init(a));
        const al = keep.allocator();
        const block = mem.new(al, Block{ .name, .one = .init(a), .keep = al });
        return .{
            .r = .{ .a = al, .s = "", .opts, .diag, .buf = .init(al), .block },
            .name,
            .source,
            .keep,
            .said = if (diag == null) .{} else null
        };
    }

    @arena
    pub fn deinit(self: *Each) void {
        const a = self.keep.backing;
        self.r.block.!.one.deinit();
        self.keep.deinit();
        mem.destroy(a, self.keep);
    }

    /// 和给出去的那一块一起放掉的内存：从它算出来的字放这里，到下一次 next 为止
    pub fn one(self: *Each) mem.Allocator { return self.r.block.!.one.allocator(); }

    pub fn next(self: *Each) !?*const Node {
        const d = if (self.said) |*d| d else return self.advance();
        self.r.diag = d; // 这个 Each 可能挪过地方
        return self.advance() catch |e| {
            errdefer attach(d);
            return e;
        };
    }

    fn advance(self: *Each) !?*const Node {
        const r = &self.r;
        const b = r.block.!;
        if (!self.begun) {
            self.begun = true;
            r.s = try r.decoded(self.source);
            r.whole = r.s;
            try r.before();
        }
        if (b.given == b.ready.items.len) {
            b.ready.clear();
            b.given = 0;
            b.one.reset();
            while (b.ready.items.len == 0) {
                if (b.done) return null;
                if (try r.step(0)) continue;
                b.done = true;
                try r.after();
            }
        }
        b.given += 1;
        return b.ready.items[b.given - 1];
    }
};

// Each 用的：正在读的那一块在 one 里，外面几层的元素一层一个、反复用
const Block = struct {
    name: []const u8,
    one: mem.Arena,
    keep: mem.Allocator,
    from: ?usize = null, // 这一块是第几层的
    outer: RawList(*Outer) = .{},
    ready: RawList(*const Node) = .{}, // 读好了的：平常一个，一个实体里带着几个时是几个
    given: usize = 0,
    done: bool = false,
};
const Outer = struct { node: Node, attrs: RawList(Attr) = .{} };

const most_depth = 1000;
const most_expanded: usize = 8 << 20; // 实体一共展开成多少（十亿个笑）

const Entity = struct { value: []const u8, outside: bool = false, open: bool = false };
const Frame = struct { node: *Node, kids: RawList(Kid) = .{} };

const Reader = struct {
    @arena a: mem.Allocator,
    s: []const u8,
    i: usize = 0,
    whole: []const u8 = "", // 整份；正在读一个实体的字时 s 是它的
    opts: Options,
    diag: ?*Diagnostic,
    stack: RawList(Frame) = .{},
    root: ?*Node = null,
    run: []const u8 = "", // 攒着的一段字：只有一截时是它，几截的在 buf 里
    buf: List(u8),
    entities: HashMap([]const u8, Entity) = .{},
    expanded: usize = 0,
    block: ?*Block = null, // 一块块读的（Each）；整份读的是 null
    partial: bool = false, // DTD 有没读的部分：没声明的实体可能在那里

    fn fail(self: *Reader, at: usize, why: []const u8) anyerror {
        if (self.diag) |d| {
            // 在实体的字里面的：说成引用它的地方
            const in_whole = self.s.ptr == self.whole.ptr;
            d.set(self.whole, if (in_whole) at else self.outer_at, why);
        }
        return error.bad_xml;
    }

    outer_at: usize = 0,

    fn said(self: *Reader, s: fmt.Interp) []const u8 { return fmt.alloc_print(self.a, s); }

    // 转成 UTF-8、换行都是 \n；抄了一份
    fn decoded(self: *Reader, source: []const u8) ![]const u8 {
        self.whole = source;
        self.s = source;
        var s: []const u8 = undefined;
        const bom = source.starts_with("\xef\xbb\xbf")
            or source.starts_with("\xff\xfe")
            or source.starts_with("\xfe\xff");
        const named = if (bom) "" else declared_encoding(source); // 有 BOM 的照 BOM，不管头一行怎么写
        const from = if (named.len == 0) charset.Charset.utf_8 else charset.Charset.from_name(named)
            ?? return self.fail(0, self.said($"unknown encoding '{named}'"));
        // 写着 GBK、其实已经转成 UTF-8 的（读进来的人转过了，没改头一行）：不再转
        const done = from == .utf_8 or (text.first_invalid(source) == null and from != .iso_2022_jp);
        if (done and !bom) if (text.first_invalid(source)) |k| {
            self.s = mem.dupe(self.a, u8, source);
            self.whole = self.s;
            return self.fail(k, "this isn't UTF-8 (and no other encoding is named at the top)");
        }
        s = charset.decode(self.a, source, if (done) .utf_8 else from);
        if (s.index_of_byte('\r') != null) {
            const out = mem.alloc(self.a, u8, s.len);
            var n: usize = 0;
            for c, i in s, [0..) {
                if (c == '\n' and i > 0 and s[i - 1] == '\r') continue;
                out[n] = if (c == '\r') '\n' else c;
                n += 1;
            }
            s = out[0..n];
        }
        self.s = s;
        self.whole = s;
        if (bad_char(s)) |i| return self.fail(i, "XML can't hold this control character");
        return s;
    }

    fn at_text(self: *const Reader, x: []const u8) bool { return self.s[self.i..].starts_with(x); }

    fn spaces(self: *Reader) bool {
        const from = self.i;
        while (self.i < self.s.len and is_space(self.s[self.i])) self.i += 1;
        return self.i != from;
    }

    fn name(self: *Reader) ![]const u8 {
        const from = self.i;
        var first = true;
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (c < 0x80) {
                if (!(ascii.is_alpha(c) or c in .{ '_', ':' } or !first and (ascii.is_digit(c) or c in .{ '-', '.' })))
                    break;
                self.i += 1;
            } else {
                const d = text.decode(self.s[self.i..]);
                if (!name_char(d.cp, first)) break;
                self.i += d.len as usize;
            }
            first = false;
        }
        if (first) return self.fail(from, "expected a name");
        return self.s[from..self.i];
    }

    fn until(self: *Reader, end: []const u8, from: usize, what: []const u8) ![]const u8 {
        const n = self.s[self.i..].index_of(end) ?? return self.fail(from, self.said($"this {what} has no '{end}'"));
        const got = self.s[self.i .. self.i + n];
        self.i += n + end.len;
        return got;
    }

    fn quoted(self: *Reader, what: []const u8) ![]const u8 {
        if (self.i >= self.s.len or self.s[self.i] not in .{ '"', '\'' })
            return self.fail(self.i, self.said($"{what} goes in quotes"));
        const from = self.i;
        const q = self.s[self.i .. self.i + 1];
        self.i += 1;
        return self.until(q, from, what);
    }

    fn document(self: *Reader) !*Node {
        try self.before();
        try self.content();
        try self.after();
        return self.root.!;
    }

    // 最外面的元素以前的
    fn before(self: *Reader) !void {
        if (self.at_text("<?xml") and self.s.len > 5 and is_space(self.s[5])) try self.declaration();
        var doctype = false;
        while (true) { // 最外面的元素以前：注释、处理指令、DOCTYPE
            _ = self.spaces();
            if (self.at_text("<!--")) { _ = try self.comment(); continue; }
            if (self.at_text("<?")) { _ = try self.instruction(); continue; }
            if (self.at_text("<!DOCTYPE")) {
                if (doctype) return self.fail(self.i, "a second DOCTYPE");
                doctype = true;
                try self.doctype();
                continue;
            }
            break;
        }
        if (self.i >= self.s.len) return self.fail(self.i, "there's no element here");
        if (self.s[self.i] != '<' or self.at_text("<![")) return self.fail(self.i, "text goes inside an element");
        if (self.at_text("</") or self.at_text("<!"))
            return self.fail(self.i, "expected the element that holds the rest");
    }

    // 最外面的元素以后的
    fn after(self: *Reader) !void {
        while (true) {
            _ = self.spaces();
            if (self.at_text("<!--")) _ = try self.comment()
            else if (self.at_text("<?")) _ = try self.instruction()
            else break;
        }
        if (self.i < self.s.len)
            return self.fail(
                self.i, self.said($"the document ended with </{self.root.!.name}>: there's one element at the top")
            );
    }

    // 在 Each 要的那一块外面：读过的不留
    fn passing(self: *const Reader) bool { return if (self.block) |b| b.from == null else false; }

    // <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    fn declaration(self: *Reader) !void {
        self.i = 5;
        var step: usize = 0;
        while (true) {
            const gap = self.spaces();
            if (self.at_text("?>")) break;
            const at = self.i;
            const key = try self.name();
            const k = switch (key) { "version" => 1 as usize, "encoding" => 2, "standalone" => 3, else => 0 };
            if (!gap or k <= step or step == 0 and k != 1)
                return self.fail(at, "the first line is '<?xml version=\"1.0\" encoding=\"UTF-8\"?>'");
            step = k;
            _ = self.spaces();
            if (!self.at_text("=")) return self.fail(self.i, self.said($"expected '=' after '{key}'"));
            self.i += 1;
            _ = self.spaces();
            const v = try self.quoted("the value");
            const good = switch (k) {
                1 => v.starts_with("1.") and v.len > 2 and v[2..].all(|c| => ascii.is_digit(c)),
                2 => v.len != 0 and ascii.is_alpha(v[0])
                    and v.all(|c| => ascii.is_alnum(c) or c in .{ '.', '_', '-' }),
                else => v in .{ "yes", "no" },
            };
            if (!good)
                return self.fail(
                    at,
                    self.said($"'{v}' isn't {if (k == 1) "a version" else if (k == 2) "the name of an encoding" else "'yes' or 'no'"}")
                );
        }
        if (step == 0) return self.fail(self.i, "the first line says which version: '<?xml version=\"1.0\"?>'");
        self.i += 2;
    }

    fn comment(self: *Reader) ![]const u8 {
        const from = self.i;
        self.i += 4;
        const s = try self.until("--", from, "comment");
        if (!self.at_text(">")) return self.fail(self.i - 2, "a comment can't have '--' in it");
        self.i += 1;
        return s;
    }

    fn instruction(self: *Reader) !Kid {
        const from = self.i;
        self.i += 2;
        const target = try self.name();
        if (ascii.eql_ignore_case(target, "xml")) return self.fail(from, "'<?xml …?>' goes at the very start");
        const gap = self.spaces();
        if (!gap and !self.at_text("?>")) return self.fail(self.i, "expected a space or '?>'");
        const words = try self.until("?>", from, "instruction");
        return .{ .instruction = .{ .target, .text = words } };
    }

    // 从现在的 < 起，读到最外面的元素关上；读一个实体的字时读到它完
    fn content(self: *Reader) !void {
        const floor = self.stack.items.len;
        while (try self.step(floor)) {}
    }

    // 往前读一样东西；这一段（整份，或者一个实体的字）读完了是 false
    fn step(self: *Reader, floor: usize) !bool {
        if (self.i >= self.s.len) {
            if (self.s.ptr != self.whole.ptr) {
                if (self.stack.items.len != floor)
                    return self.fail(self.i, "an element opened in an entity is closed in it too");
                return false;
            }
            const open = self.stack.items[^1].node;
            return self.fail(open.at, self.said($"<{open.name}> is never closed"));
        }
        const c = self.s[self.i];
        if (c == '&') {
            try self.reference_in_content();
            return true;
        }
        if (c != '<') {
            const rest = self.s[self.i..];
            const piece = rest[0 .. rest.index_of_any("<&") ?? rest.len];
            if (piece.index_of("]]>")) |k| return self.fail(self.i + k, "']]>' in text is written ']]&gt;'");
            self.add_text(piece);
            self.i += piece.len;
            return true;
        }
        if (self.at_text("<![CDATA[")) {
            const from = self.i;
            self.i += 9;
            self.add_text(try self.until("]]>", from, "CDATA"));
            return true;
        }
        const comment = self.at_text("<!--");
        if (comment or self.at_text("<?")) {
            const k: Kid = if (comment) .{ .comment = try self.comment() } else try self.instruction();
            self.flush_text();
            if (!self.passing()) self.stack.items[^1].kids.push(self.a, k);
            return true;
        }
        self.flush_text();
        if (self.at_text("</")) {
            if (self.stack.items.len == floor) return self.fail(self.i, "nothing is open to close here");
            try self.close();
            return self.stack.items.len != 0;
        }
        if (self.at_text("<!"))
            return self.fail(self.i, "expected an element, a comment '<!-- … -->' or '<![CDATA[ … ]]>'");
        try self.open();
        return self.stack.items.len != 0; // <a/>
    }

    fn open(self: *Reader) !void {
        const at = self.i;
        self.i += 1;
        const called = self.name() catch return self.fail(at, "a '<' in text is written '&lt;'");
        const depth = self.stack.items.len;
        if (self.block) |b| if (b.from == null and called == b.name) { b.from = depth; self.a = b.one.allocator(); };
        const reused = if (self.passing()) self.outer(depth) else null;
        const n = if (reused) |o| &o.node else mem.create(self.a, Node);
        n.* = .{ .name = called, .at };
        var attrs: RawList(Attr) = if (reused) |o| o.attrs else .{};
        attrs.clear();
        while (true) {
            const gap = self.spaces();
            if (self.i >= self.s.len) return self.fail(at, self.said($"<{called} has no '>'"));
            if (self.s[self.i] == '>' or self.at_text("/>")) break;
            const from = self.i;
            const key = try self.name();
            if (!gap) return self.fail(from, "a space goes between two attributes");
            _ = self.spaces();
            if (!self.at_text("=")) return self.fail(self.i, self.said($"an attribute has a value: '{key}=\"…\"'"));
            self.i += 1;
            _ = self.spaces();
            const v_at = self.i;
            const raw = try self.quoted("an attribute's value");
            for x in attrs.items {
                if (x.name == key) return self.fail(from, self.said($"<{called}> has two '{key}'"));
            }
            attrs.push(self.a, .{ .name = key, .value = try self.attribute_value(raw, v_at + 1) });
        }
        n.attrs = attrs.items;
        if (reused) |o| { // Each 给的元素往外看得到外面几层
            o.attrs = attrs;
            if (depth != 0) n.parent = self.stack.items[^1].node;
        }
        if (self.stack.items.len >= most_depth)
            return self.fail(at, self.said($"elements are nested more than {most_depth} deep"));
        self.stack.push(self.a, .{ .node = n });
        if (self.s[self.i] == '>') { self.i += 1; return; }
        self.i += 2;
        self.finish_node();
    }

    fn outer(self: *Reader, depth: usize) *Outer {
        const b = self.block.!;
        if (depth == b.outer.items.len) b.outer.push(b.keep, mem.new(b.keep, Outer{ .node = .{ .name = "" } }));
        return b.outer.items[depth];
    }

    fn close(self: *Reader) !void {
        const at = self.i;
        self.i += 2;
        const called = try self.name();
        _ = self.spaces();
        const open = self.stack.items[^1].node;
        if (called != open.name) {
            const line = self.whole[0..#min(open.at, self.whole.len)].count("\n") + 1;
            return self.fail(at, self.said($"</{called}> closes nothing: <{open.name}> (line {line}) is open"));
        }
        if (!self.at_text(">")) return self.fail(self.i, "expected '>'");
        self.i += 1;
        self.finish_node();
    }

    // 最里面的那个读完了：放进外层
    fn finish_node(self: *Reader) void {
        const f = self.stack.pop().!;
        if (self.passing()) { if (self.stack.items.len == 0) self.root = f.node; return; }
        var kids = f.kids.items;
        var words: usize = 0; // 几段字
        var plain = true; // 都是空白
        var inside = false; // 有元素、注释
        for k in kids {
            if (k is .text s) {
                words += 1;
                plain = plain and s.all(|c| => is_space(c));
            } else inside = true;
        }
        if (words != 0 and plain and inside and !self.opts.keep_spaces and f.node.attr("xml:space") != "preserve") {
            var n: usize = 0;
            for k in kids { if (k is .text) continue; kids[n] = k; n += 1; }
            kids = kids[0..n];
            words = 0;
        }
        for k, i in kids, [0..) { if (k is .node x) x.place = i as u32; }
        f.node.kids = kids;
        if (words == 1) { for k in kids { if (k is .text s) f.node.text = s; } }
        else if (words > 1) {
            var out = List(u8).init(self.a);
            for k in kids { if (k is .text s) out.append_slice(s); }
            f.node.text = out.to_owned_slice();
        }
        if (self.stack.items.len == 0) {
            self.root = f.node;
            if (self.block) |b| { b.from = null; b.ready.push(b.keep, f.node); self.a = b.keep; } // 要的就是最外面的
            return;
        }
        const up = &self.stack.items[^1];
        f.node.parent = up.node;
        if (self.block) |b| if (b.from == self.stack.items.len) { // 要的那一块读完了
            b.from = null;
            b.ready.push(b.keep, f.node);
            self.a = b.keep;
            return;
        };
        up.kids.push(self.a, .{ .node = f.node });
    }

    fn add_text(self: *Reader, piece: []const u8) void {
        if (piece.len == 0) return;
        if (self.run.len == 0 and self.buf.items.len == 0) { self.run = piece; return; }
        if (self.buf.items.len == 0) self.buf.append_slice(self.run);
        self.buf.append_slice(piece);
    }

    fn flush_text(self: *Reader) void {
        const s = if (self.passing()) ""
            else if (self.buf.items.len != 0) mem.dupe(self.a, u8, self.buf.items)
            else self.run;
        self.run = "";
        self.buf.clear();
        if (s.len != 0) self.stack.items[^1].kids.push(self.a, .{ .text = s });
    }

    // & 起的一个引用：字（内建的、&#65;）是 text，声明过的实体是 entity
    const Reference = union(enum) { text: []const u8, entity: []const u8 };

    fn reference(self: *Reader) !Reference {
        const at = self.i;
        self.i += 1;
        if (self.at_text("#")) {
            self.i += 1;
            const hex = self.at_text("x");
            if (hex) self.i += 1;
            const from = self.i;
            var v: u32 = 0;
            while (self.i < self.s.len
                    and (if (hex) ascii.is_hex(self.s[self.i]) else ascii.is_digit(self.s[self.i]))) : (self.i += 1) {
                const c = self.s[self.i];
                const digit = if (c <= '9') c - '0' else (c | 0x20) - 'a' + 10;
                v = #min(v *| (if (hex) 16 else 10) +| digit as u32, 0x110000);
            }
            if (self.i == from or !self.at_text(";"))
                return self.fail(at, "a character by its number is '&#65;' or '&#x41;'");
            self.i += 1;
            if (!xml_char(v)) return self.fail(at, "XML can't hold this character");
            var four: [4]u8 = undefined;
            return .{ .text = mem.dupe(self.a, u8, four[0..text.encode(v, &four)]) };
        }
        const word = self.name() catch return self.fail(at, "a '&' in text is written '&amp;'");
        if (!self.at_text(";")) return self.fail(at, "a '&' in text is written '&amp;'");
        self.i += 1;
        switch (word) {
            "lt" => return .{ .text = "<" },
            "gt" => return .{ .text = ">" },
            "amp" => return .{ .text = "&" },
            "quot" => return .{ .text = "\"" },
            "apos" => return .{ .text = "'" },
            else => {},
        }
        if (self.entities.contains(word)) return .{ .entity = word };
        if (self.opts.entity) |f| if (f(word)) |s| return .{ .text = s };
        return self.fail(
            at,
            self.said($"the entity '{word}' isn't declared{if (self.partial) " in what is read (the DTD's other files aren't)" else ""}")
        );
    }

    fn enter_entity(self: *Reader, word: []const u8, at: usize) !*Entity {
        const e = self.entities.get_ptr(word).!;
        if (e.outside) return self.fail(at, self.said($"the entity '{word}' is another file, which isn't read"));
        if (e.open) return self.fail(at, self.said($"the entity '{word}' has itself in it"));
        self.expanded += e.value.len;
        if (self.expanded > most_expanded) return self.fail(at, "the entities add up to too much text");
        return e;
    }

    fn reference_in_content(self: *Reader) !void {
        const at = self.i;
        const word = switch (try self.reference()) { .text => |s| { self.add_text(s); return; }, .entity => |w| w };
        const e = try self.enter_entity(word, at);
        e.open = true;
        const s = self.s;
        const i = self.i;
        if (s.ptr == self.whole.ptr) self.outer_at = at;
        self.s = e.value;
        self.i = 0;
        try self.content();
        self.s = s;
        self.i = i;
        self.entities.get_ptr(word).!.open = false;
    }

    // 属性的值：引用换掉，换行、制表符是空格
    fn attribute_value(self: *Reader, raw: []const u8, at: usize) ![]const u8 {
        if (raw.index_of_byte('<')) |k| return self.fail(at + k, "a '<' in an attribute is written '&lt;'");
        if (raw.index_of_any("&\t\n") == null) return raw;
        var out = List(u8).init(self.a);
        try self.expand(raw, at, &out);
        return out.to_owned_slice();
    }

    fn expand(self: *Reader, raw: []const u8, at: usize, out: *List(u8)) !void {
        const s = self.s;
        const i = self.i;
        self.s = s[0..s.len]; // 下面只借 reference 来读
        var k: usize = 0;
        while (k < raw.len) {
            const c = raw[k];
            if (c != '&') { out.push(if (c in .{ '\n', '\t' }) ' ' else c); k += 1; continue; }
            self.s = raw;
            self.i = k;
            if (s.ptr == self.whole.ptr) self.outer_at = at + k;
            const got = try self.reference();
            k = self.i;
            switch (got) {
                .text => |x| out.append_slice(x),
                .entity => |word| {
                    const e = try self.enter_entity(word, k);
                    if (e.value.index_of_byte('<') != null)
                        return self.fail(
                            k, self.said($"the entity '{word}' has a '<' in it, which an attribute can't hold")
                        );
                    e.open = true;
                    try self.expand(e.value, 0, out);
                    self.entities.get_ptr(word).!.open = false;
                },
            }
        }
        self.s = s;
        self.i = i;
    }

    // <!DOCTYPE name SYSTEM "…" [ … ]>：只要里面声明的实体
    fn doctype(self: *Reader) !void {
        const from = self.i;
        self.i += 9;
        if (!self.spaces()) return self.fail(self.i, "expected a space after '<!DOCTYPE'");
        _ = try self.name();
        const gap = self.spaces();
        if (gap and (self.at_text("SYSTEM") or self.at_text("PUBLIC"))) {
            try self.outside_id();
            self.partial = true;
            _ = self.spaces();
        }
        if (self.at_text("[")) {
            self.i += 1;
            while (true) {
                _ = self.spaces();
                if (self.i >= self.s.len) return self.fail(from, "this DOCTYPE has no ']'");
                if (self.at_text("]")) { self.i += 1; break; }
                if (self.at_text("<!--")) { _ = try self.comment(); continue; }
                if (self.at_text("<?")) { _ = try self.instruction(); continue; }
                if (self.at_text("%")) { // 参数实体：展开的多半在别的文件里
                    self.i += 1;
                    _ = try self.name();
                    if (!self.at_text(";")) return self.fail(self.i, "expected ';'");
                    self.i += 1;
                    self.partial = true;
                    continue;
                }
                if (self.at_text("<!ENTITY")) { try self.entity(); continue; }
                if (!self.at_text("<!ELEMENT") and !self.at_text("<!ATTLIST") and !self.at_text("<!NOTATION"))
                    return self.fail(self.i, "expected a declaration, '<!ENTITY name \"value\">'");
                try self.skip_declaration();
            }
            _ = self.spaces();
        }
        if (!self.at_text(">")) return self.fail(self.i, "expected '>' at the end of the DOCTYPE");
        self.i += 1;
    }

    fn outside_id(self: *Reader) !void {
        const public = self.at_text("PUBLIC");
        self.i += 6;
        if (!self.spaces()) return self.fail(self.i, "expected a space");
        _ = try self.quoted("the address");
        if (!public) return;
        if (!self.spaces()) return self.fail(self.i, "expected a space");
        _ = try self.quoted("the address");
    }

    fn skip_declaration(self: *Reader) !void {
        const from = self.i;
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (c in .{ '"', '\'' }) { _ = try self.quoted("this"); continue; }
            self.i += 1;
            if (c == '>') return;
            if (c == '<' and self.i != from + 1) break;
        }
        return self.fail(from, "this declaration has no '>'");
    }

    fn entity(self: *Reader) !void {
        const from = self.i;
        self.i += 8;
        if (!self.spaces()) return self.fail(self.i, "expected a space after '<!ENTITY'");
        const parameter = self.at_text("%");
        if (parameter) {
            self.i += 1;
            if (!self.spaces()) return self.fail(self.i, "expected a space after '%'");
        }
        const word = try self.name();
        if (!self.spaces()) return self.fail(self.i, "expected a space after the entity's name");
        var e = Entity{ .value = "", .outside = true };
        if (self.at_text("SYSTEM") or self.at_text("PUBLIC")) {
            try self.outside_id();
            const gap = self.spaces();
            if (gap and !parameter and self.at_text("NDATA")) {
                self.i += 5;
                if (!self.spaces()) return self.fail(self.i, "expected a space after 'NDATA'");
                _ = try self.name();
            }
        } else {
            const at = self.i + 1;
            const raw = try self.quoted("the entity's value");
            e = .{ .value = try self.entity_value(raw, at) };
        }
        _ = self.spaces();
        if (!self.at_text(">")) return self.fail(from, "this '<!ENTITY' has no '>'");
        self.i += 1;
        if (!parameter and !self.entities.contains(word)) self.entities.put(self.a, word, e); // 头一次声明的算
    }

    // 声明里的值：&#65; 现在就换，&name; 用到时才换
    fn entity_value(self: *Reader, raw: []const u8, at: usize) ![]const u8 {
        if (raw.index_of_byte('%')) |k| return self.fail(at + k, "a '%' in an entity's value is written '&#37;'");
        if (raw.index_of_byte('&') == null) return raw;
        var out = List(u8).init(self.a);
        const s = self.s;
        const i = self.i;
        var k: usize = 0;
        while (k < raw.len) {
            if (raw[k] != '&') { out.push(raw[k]); k += 1; continue; }
            self.i = at + k; // raw 就是 s 里的一段
            if (raw[k..].starts_with("&#")) {
                out.append_slice((try self.reference()).text);
            } else {
                self.i += 1;
                _ = self.name() catch return self.fail(at + k, "a '&' in an entity's value is written '&#38;'");
                if (!self.at_text(";")) return self.fail(at + k, "a '&' in an entity's value is written '&#38;'");
                self.i += 1;
                out.append_slice(s[at + k .. self.i]);
            }
            k = self.i - at;
        }
        self.i = i;
        return out.to_owned_slice();
    }
};

// 头一行写着的编码；没写是 ""
fn declared_encoding(s: []const u8) []const u8 {
    if (!s.starts_with("<?xml")) return "";
    const line = s[0 .. s.index_of("?>") ?? return ""];
    const k = line.index_of("encoding") ?? return "";
    const q = line[k..].index_of_any("\"'") ?? return "";
    const rest = line[k + q + 1 ..];
    return rest[0 .. rest.index_of_any("\"'") ?? return ""];
}

fn is_space(c: u8) bool { return c in .{ ' ', '\t', '\n', '\r' }; }

fn xml_char(c: u32) bool {
    return c in .{ 9, 10, 13 }
        or c >= 0x20 and c <= 0xd7ff
        or c >= 0xe000 and c <= 0xfffd
        or c >= 0x10000 and c <= 0x10ffff;
}

// 头一个 XML 装不下的字：换行、制表符以外的控制字符，U+FFFE、U+FFFF
fn bad_char(s: []const u8) ?usize {
    for c, i in s, [0..) {
        if (c < 0x20 and c not in .{ 9, 10, 13 }) return i;
        if (c == 0xef and i + 2 < s.len and s[i + 1] == 0xbf and s[i + 2] >= 0xbe) return i;
    }
    return null;
}

// 名字里能有的字（XML 1.0 第五版的表）；first：打头的
fn name_char(c: u32, first: bool) bool {
    const start = [_][2]u32{
        .{ 0xc0, 0xd6 }, .{ 0xd8, 0xf6 }, .{ 0xf8, 0x2ff }, .{ 0x370, 0x37d }, .{ 0x37f, 0x1fff }, .{ 0x200c, 0x200d },
        .{ 0x2070, 0x218f }, .{ 0x2c00, 0x2fef }, .{ 0x3001, 0xd7ff }, .{ 0xf900, 0xfdcf }, .{ 0xfdf0, 0xfffd },
        .{ 0x10000, 0xeffff }
    };
    for r in start { if (c >= r[0] and c <= r[1]) return true; }
    return !first and (c == 0xb7 or c >= 0x300 and c <= 0x36f or c in .{ 0x203f, 0x2040 });
}

// ---------------------------------------------------------------- 写

/// indent：每一层缩进几格，0 是写在一行里；header：头一行写 <?xml …?>
pub const Layout = struct { indent: u8 = 0, header: bool = true };

/// 边算边写：open、leaf、text、comment、close。元素里写过字的（字和元素混着）不再缩进，免得多出空白
pub const Out = struct {
    w: io.Writer,
    layout: Layout,
    names: List([]u8), // 开着的
    mixed: List(bool), // 它里面有没有写过字
    empty: bool = true, // 最里面那个还什么都没写：> 还没写出去
    begun: bool = false,

    pub fn init(a: mem.Allocator, w: io.Writer, layout: Layout = .{}) Out {
        return .{ .w, .layout, .names = .init(a), .mixed = .init(a) };
    }

    pub fn deinit(self: *Out) void {
        for n in self.names.items { mem.free(self.names.a, n); }
        self.names.deinit();
        self.mixed.deinit();
    }

    /// 开一个元素。属性是结构体（.{ .version = "2.0", .width = 3 }，null 的不写），名字里有 - 或 : 的写 &[_]xml.Attr{ … }
    @also_called("start", "begin", "start_element", "start_tag")
    pub fn open(self: *Out, name: []const u8, attrs: $A) !void {
        try self.start(name, attrs);
        self.names.push(mem.dupe(self.names.a, u8, name));
        self.mixed.push(false);
        self.empty = true;
    }

    /// 只有字的一个元素：<title>Q &amp; A</title>
    @also_called("element", "write_element_string", "text_element")
    pub fn leaf(self: *Out, name: []const u8, attrs: $A, words: []const u8) !void {
        try self.start(name, attrs);
        if (words.len == 0) return self.w.write("/>");
        try self.w.write(">");
        try write_escaped(self.w, words, false);
        try self.w.print($"</{name}>");
    }

    pub fn text(self: *Out, words: []const u8) !void {
        if (self.names.items.len == 0) return error.nothing_open;
        try self.inside();
        self.mixed.items[^1] = true;
        try write_escaped(self.w, words, false);
    }

    pub fn comment(self: *Out, words: []const u8) !void {
        if (words.contains("--") or words.ends_with("-")) return error.bad_text; // 注释里装不下
        try self.line();
        try self.w.print($"<!--{words}-->");
    }

    @also_called("end", "end_element", "end_tag")
    pub fn close(self: *Out) !void {
        const name = self.names.pop() ?? return error.nothing_open;
        defer mem.free(self.names.a, name);
        const mixed = self.mixed.pop().!;
        if (self.empty) try self.w.write("/>") else {
            if (!mixed) try self.new_line();
            try self.w.print($"</{name}>");
        }
        self.empty = false;
    }

    /// 没关的都关上；末尾换行（写了缩进的）
    pub fn finish(self: *Out) !void {
        while (self.names.items.len != 0) try self.close();
        if (self.layout.indent != 0) try self.w.write("\n");
    }

    fn start(self: *Out, name: []const u8, attrs: $A) !void {
        try check_name(name);
        try self.line();
        try self.w.print($"<{name}");
        if (comptime #type_kind(A) in .{ .slice, .pointer }) { // []const Attr、&[_]Attr{ … }
            const list: []const Attr = attrs;
            for x in list { try write_attr(self.w, x.name, x.value); }
        } else for f in #fields(A) {
            const v = #field(attrs, f.name);
            if (comptime #type_kind(f.type) == .optional) { if (v) |x| try shown_attr(self.w, f.name, x); }
            else try shown_attr(self.w, f.name, v);
        }
        self.empty = false;
    }

    // 开着的元素里面要写东西了：先把它的 > 写出去
    fn inside(self: *Out) !void {
        if (self.empty and self.names.items.len != 0) try self.w.write(">");
        self.empty = false;
    }

    fn line(self: *Out) !void {
        if (!self.begun) {
            self.begun = true;
            if (self.layout.header) try self.w.write("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
            return;
        }
        try self.inside();
        if (self.names.items.len == 0 or !self.mixed.items[^1]) try self.new_line();
    }

    fn new_line(self: *Out) !void {
        if (self.layout.indent != 0)
            try self.w.print($"\n{fmt.repeated(" ", self.names.items.len * self.layout.indent as usize)}");
    }
};

/// 一个元素（连里面的）写成一段字
pub fn to_text(a: mem.Allocator, node: *const Node, layout: Layout = .{}) ![]const u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    var x = Out.init(a, out.writer(), layout);
    defer x.deinit();
    try write(&x, node);
    try x.finish();
    return out.to_owned_slice();
}

/// 把一个元素写进 out（接在开着的元素里面）
pub fn write(out: *Out, node: *const Node) !void {
    try out.open(node.name, node.attrs);
    // 有字又有元素的，从头就不缩进
    if (node.text.len != 0) out.mixed.items[^1] = true;
    for k in node.kids {
        switch (k) {
            .node => |n| try write(out, n),
            .text => |s| try out.text(s),
            .comment => |s| try out.comment(s),
            .instruction => |x| {
                try out.line();
                try out.w.print($"<?{x.target}{if (x.text.len == 0) "" else " "}{x.text}?>");
            },
        }
    }
    try out.close();
}

fn shown_attr(w: io.Writer, name: []const u8, v: $T) !void {
    if (comptime #type_kind(T) == .slice and #elem(T) == u8) return write_attr(w, name, v);
    try check_name(name);
    try w.print($" {name}=\"");
    var inner = Escaping{ .w };
    try (&inner as io.Writer).print($"{v}");
    try w.write("\"");
}

fn write_attr(w: io.Writer, name: []const u8, v: []const u8) !void {
    try check_name(name);
    try w.print($" {name}=\"");
    try write_escaped(w, v, true);
    try w.write("\"");
}

// 属性的值里数、日期这些打出来的字，转义了再写
const Escaping = struct {
    w: io.Writer,

    pub fn write(self: *Escaping, s: []const u8) !void { return write_escaped(self.w, s, true); }
};

fn write_escaped(w: io.Writer, s: []const u8, in_attr: bool) !void {
    if (bad_char(s) != null or text.first_invalid(s) != null) return error.bad_text; // XML 装不下（控制字符、不是 UTF-8）
    var from: usize = 0;
    for c, i in s, [0..) {
        const said = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '\r' => "&#13;",
            '"' => if (in_attr) "&quot;" else continue,
            '\n' => if (in_attr) "&#10;" else continue,
            '\t' => if (in_attr) "&#9;" else continue,
            else => continue,
        };
        try w.write(s[from..i]);
        try w.write(said);
        from = i + 1;
    }
    return w.write(s[from..]);
}

fn check_name(name: []const u8) !void {
    var first = true;
    var i: usize = 0;
    while (i < name.len) {
        const d = text.decode(name[i..]);
        const good = if (d.cp < 0x80) ascii.is_alpha(d.cp as u8) or d.cp in .{ '_', ':' }
            or !first and (ascii.is_digit(d.cp as u8) or d.cp in .{ '-', '.' })
            else name_char(d.cp, first);
        if (!good) return error.bad_name;
        first = false;
        i += d.len as usize;
    }
    if (first) return error.bad_name;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

const sample =
    \\<?xml version='1.0' encoding="UTF-8"?>
    \\<!-- 说明 -->
    \\<rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
    \\  <channel>
    \\    <title>新闻 &amp; 事</title>
    \\    <item guid='a"1'>
    \\      <title><![CDATA[一 <b>粗</b>]]> &#x4e8c;</title>
    \\      <media:thumbnail url="x.png?a=1&amp;b=2"/>
    \\    </item>
    \\    <item><title>第二条</title><p>一<b>二</b>三</p></item>
    \\  </channel>
    \\</rss>
;

test "读成树：孩子、一层层往下、任何一层的；CDATA 和字符引用接成一段；缩进的空白不留，混着的照留" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parse(a, sample);
    try #expect(root.name == "rss" and root.attr("version") == "2.0" and root.attr("no") == null);
    try #expect(root.text_of("channel/title") == "新闻 & 事" and root.text_of("channel/none") == null);
    var n: usize = 0;
    for item in root.all("item") { n += item.children().first().!.text.len; }
    try #expect(n == "一 <b>粗</b> 二第二条".len);
    const thumb = root.all("media:thumbnail").first().!;
    try #expect(thumb.attr("url") == "x.png?a=1&b=2" and thumb.local_name() == "thumbnail");
    try #expect(thumb.namespace() == "http://search.yahoo.com/mrss/" and root.namespace() == null);
    try #expect(root.child("channel").!.kids.len == 3 and root.child("channel").!.text == "");
    const p = root.all("p").first().!;
    try #expect(p.kids.len == 3 and p.text == "一三" and p.inner_text(a) == "一二三");
    try #expect(root.child("channel/item").!.attr("guid") == "a\"1");
    try #expect((try parse(a, "<a> <b/> </a>", .{ .keep_spaces = true })).kids.len == 3);
    try #expect((try parse(a, "<a xml:space='preserve'> <b/> </a>")).kids.len == 3);
}

test "写错的说在哪、为什么" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    for x in [_][2][]const u8{
        .{ "<a>\n  <b></a>", "line 2, column 6: </a> closes nothing: <b> (line 2) is open" },
        .{ "<a>\n<b>", "line 2, column 1: <b> is never closed" },
        .{ "<a>1 < 2</a>", "line 1, column 6: a '<' in text is written '&lt;'" },
        .{ "<a>Q & A</a>", "line 1, column 6: a '&' in text is written '&amp;'" },
        .{ "<a>&nbsp;</a>", "line 1, column 4: the entity 'nbsp' isn't declared" },
        .{ "<a x=1/>", "line 1, column 6: an attribute's value goes in quotes" },
        .{ "<a x='1'y='2'/>", "line 1, column 9: a space goes between two attributes" },
        .{ "<a x='1' x='2'/>", "line 1, column 10: <a> has two 'x'" },
        .{ "<a/><b/>", "line 1, column 5: the document ended with </a>: there's one element at the top" },
        .{ "", "line 1, column 1: there's no element here" },
        .{ "<![CDATA[x]]><a/>", "line 1, column 1: text goes inside an element" },
        .{ "<a>\x01</a>", "line 1, column 4: XML can't hold this control character" },
        .{
            "<?xml version=\"1.0\" encoding=\"klingon\"?><a/>",
            "line 1, column 1: unknown encoding 'klingon'"
        },
        .{
            "<!DOCTYPE a [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><a>&x;</a>",
            "line 1, column 58: the entity 'x' is another file, which isn't read"
        }
    } {
        var d = Diagnostic{};
        if (parse_diag(arena.allocator(), x[0], .{}, &d)) |_| return error.accepted else |_| {}
        try #expect(fmt.alloc_print(arena.allocator(), $"{&d}") == x[1]);
    }
}

test "实体：声明过的展开（带标记的也是）、套着自己的和十亿个笑拦住；编码" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parse(
        a, "<!DOCTYPE a [<!ENTITY who \"小&#28385;\"><!ENTITY hi '<b>你好 &who;</b>'>]><a t='&who;!'>&hi;，&who;</a>"
    );
    try #expect(root.attr("t") == "小满!"
        and root.inner_text(a) == "你好 小满，小满"
        and root.text_of("b") == "你好 小满");
    try #expect_error(error.bad_xml, parse(a, "<!DOCTYPE a [<!ENTITY x '&y;'><!ENTITY y '&x;'>]><a>&x;</a>"));
    var bomb = List(u8).init(a);
    bomb.print($"<!DOCTYPE a [<!ENTITY x0 'hahahahahaha'>");
    for i in [1..9] { bomb.print($"<!ENTITY x{i} '{fmt.repeated(fmt.alloc_print(a, $"&x{i - 1};"), 10)}'>"); }
    bomb.print($"]><a>&x9;</a>");
    var d = Diagnostic{};
    try #expect_error(error.bad_xml, parse_diag(a, bomb.items, .{}, &d));
    try #expect(d.message().contains("too much text"));
    try #expect((try parse(a, "<a>&nbsp;x</a>", .{ .entity = |n| => if (n == "nbsp") "\u{a0}"
        else null })).text == "\u{a0}x");
    try #expect((try parse(a, "\xff\xfe<\0a\0>\0\x2d\x4e<\0/\0a\0>\0")).text == "中");
    try #expect((try parse(a, "<?xml version='1.0' encoding='ISO-8859-1'?><a>\xe9</a>")).text == "é");
    try #expect((try parse(a, "\xef\xbb\xbf<?xml version='1.0' encoding='ISO-8859-1'?><a>é</a>")).text == "é");
    try #expect((try parse(a, "<?xml version='1.0' encoding='gb2312'?><a>\xc4\xe3\xba\xc3</a>")).text == "你好");
    try #expect((try parse(a, "<?xml version='1.0' encoding='gb2312'?><a>你好</a>")).text == "你好"); // 转过了，头一行没改
    try #expect((try parse(a, "<a>1\r\n2\r3</a>")).text == "1\n2\n3");
}

test "边算边写：缩进、转义、数和可空的属性；树写出去再读回来一样" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var got = List(u8).init(a);
    var out = Out.init(a, got.writer(), .{ .indent = 2 });
    const none: ?u32 = null;
    try out.open("rss", .{ .version = "2.0", .n = 3 as u8, .no = none });
    try out.leaf("title", .{}, "Q & A <1>");
    try out.open("p", &[_]Attr{.{ .name = "xml:lang", .value = "\"zh\"\n" }});
    try out.text("一");
    try out.leaf("b", .{}, "二");
    try out.close();
    try out.open("empty", .{});
    try out.finish();
    defer out.deinit();
    try #expect(got.items ==
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<rss version="2.0" n="3">
        \\  <title>Q &amp; A &lt;1&gt;</title>
        \\  <p xml:lang="&quot;zh&quot;&#10;">一<b>二</b></p>
        \\  <empty/>
        \\</rss>
        \\
    );
    try #expect_error(error.bad_name, out.open("1a", .{}));
    try #expect_error(error.bad_text, out.comment("a--b"));
    const root = try parse(a, sample);
    const once = try to_text(a, root, .{ .indent = 4 });
    try #expect(try to_text(a, try parse(a, once), .{ .indent = 4 }) == once);
    try #expect((try parse(a, once)).all("p").first().!.inner_text(a) == "一二三");
}

fuzz "XML：任意字节不崩；读得成的写出来再读还是一样" |data| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const root = parse(a, data) catch return;
    const once = try to_text(a, root);
    try #expect(try to_text(a, try parse(a, once)) == once);
}

test "Each：一块块地读，和整份读的一样；外面几层看得到、不留" {
    const a = testing.allocator();
    const doc = "<?xml version='1.0'?><!DOCTYPE r [<!ENTITY two '<i n=\"3\">c</i><i n=\"4\"/>'>]>\n<r v=\"1\"> x <!-- c --><g id=\"g1\"><i n=\"1\">a <b>&amp; b</b></i>zz<i n=\"2\"><i n=\"in\"/></i></g>&two;<g id=\"g2\"/></r>\n<!-- end -->";
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var got = List(u8).init(al);
    var it = Each.init(a, doc, "i");
    defer it.deinit();
    while (try it.next()) |x| {
        const up = x.parent.!;
        got.print($"{x.attr("n") ?? ""}:{x.inner_text(al)}:{up.name}{up.attr("id") ?? up.attr("v") ?? ""} ");
    }
    try #expect(got.items == "1:a & b:gg1 2::gg1 3:c:r1 4::r1 " and try it.next() == null);
    var whole = Each.init(a, "<r><a/>t</r>", "r"); // 最外面的那个
    defer whole.deinit();
    try #expect((try whole.next()).!.kids.len == 2 and try whole.next() == null);
    var none = Each.init(a, "<r><a/></r>", "x");
    defer none.deinit();
    try #expect(try none.next() == null);
    var d = Diagnostic{};
    var bad = Each.init(a, "<r><i/>\n<i></r>", "i", .{}, &d); // 前面好的照给，到坏的地方才说
    defer bad.deinit();
    try #expect((try bad.next()).!.name == "i");
    try #expect_error(error.bad_xml, bad.next());
    try #expect(d.line == 2);
}
