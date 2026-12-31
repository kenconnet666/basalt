// 把标签搭成树（WHATWG 的 HTML 标准第 13.2.6 节）：没关的替它关、放错地方的挪走、缺的 <html>、<tbody> 补上，
// 和浏览器搭出来的一样。初稿从 Go 的 golang.org/x/net/html（BSD，见 LICENSE-go）转来，拿 html5lib 的用例集对过。
// 和标准不一样的三处（防有人拿网页撑爆内存，自己定的）：套到 512 层就不再往里套（Chrome 也是这样）；
// 没关的 <b>、<i> 一遍遍补出来的有个上限；一个标签上的属性再多也不慢。
import std.core.collections.{HashMap, List};
import std.core.mem;
import std.core.text.ascii;
import .node.{Node, Tag, Space};
import .token.{Attr, Token, Tokenizer, is_space};

pub const Options = struct {
    /// 当成开着脚本的浏览器：<noscript> 里面是一段字。关着时是真的元素
    scripting: bool = false
};

const max_depth = 512;

const Event = enum { text, start, end, comment, doctype, eof };

const Mode = enum {
    initial, before_html, before_head, in_head, in_head_noscript, after_head, in_body, text, in_table, in_caption,
    in_column_group,
    in_table_body, in_row, in_cell, in_template, after_body, in_frameset, after_frameset, after_after_body,
    after_after_frameset,
};

const Scope = enum { default, list_item, button, table };

pub const Parser = struct {
    @arena a: mem.Allocator,
    tokens: Tokenizer,
    doc: *Node,
    opts: Options,
    // 眼前的这个
    event: Event = .eof,
    tag: Tag = .other,
    tok: Token = undefined,
    // 开着的元素；开着的 <b>、<a> 这些（null 是格子、按钮的界线，不越过它补）
    open: List(*Node),
    styles: List(?*Node),
    templates: List(Mode),
    mode: Mode = .initial,
    back_to: Mode = .initial, // <script>、<title> 完了回哪
    head: ?*Node = null,
    form: ?*Node = null,
    context: ?*Node = null, // 片段：写在它里面
    frameset_ok: bool = true,
    fostering: bool = false, // 表格里放错地方的：挪到表格前面
    quirks: bool = false,
    skip_newline: bool = false, // <pre>、<textarea> 后面头一个换行不算
    remade: usize = 0, // 补出来的 <b>、<i> 有几个
    seen: usize = 0,
    growing: HashMap(*Node, List(u8)), // 一段段接起来的字

    pub fn init(@arena a: mem.Allocator, source: []const u8, opts: Options) Parser {
        return .{
            .a, .tokens = .{ .a, .s = source }, .doc = mem.new(a, Node{ .kind = .document }), .opts,
            .open = .init(a), .styles = .init(a), .templates = .init(a), .growing = .{}
        };
    }

    /// 整篇
    pub fn run(self: *Parser) *Node {
        self.read_all();
        return self.doc;
    }

    /// 一截网页，写在 inside 里面的："td"、"select"、"svg path"
    pub fn run_inside(self: *Parser, inside: []const u8) *Node {
        self.enter_fragment(inside);
        self.read_all();
        const root = self.doc.first.!;
        const out = mem.new(self.a, Node{ .kind = .document });
        while (root.first) |n| { out.append(n); }
        return out;
    }

    fn read_all(self: *Parser) void {
        while (true) {
            self.tokens.cdata = if (self.current()) |n| n.space != .html else false;
            self.tok = self.tokens.next() ?? break;
            self.seen += 1;
            self.event = switch (self.tok.kind) {
                .text => .text,
                .start => .start,
                .end => .end,
                .comment => .comment,
                .doctype => .doctype
            };
            self.tag = if (self.tok.name.len != 0) Tag.of(self.tok.name) else .other;
            if (self.skip_newline) {
                self.skip_newline = false;
                if (self.event == .text) if (self.tok.data.strip_prefix("\n")) |rest| {
                    if (rest.len == 0) continue;
                    self.tok.data = rest;
                }
            }
            if (self.event == .start and self.open.items.len >= max_depth and !self.is_raw(self.tag)) {
                self.top().append(self.element()); // 太深了：放下，不进去
                continue;
            }
            self.step();
        }
        self.event = .eof;
        self.step();
        var it = self.growing.iter();
        while (it.next()) |e| { e.key.data = e.value.items; }
    }

    fn enter_fragment(self: *Parser, inside: []const u8) void {
        const space: Space = if (inside.starts_with("svg ")) .svg
            else if (inside.starts_with("math ")) .math
            else .html;
        const name = if (space == .html) inside else inside.after(" ");
        const tag = if (space == .html) Tag.of(name) else .other;
        self.context = mem.new(self.a, Node{ .kind = .element, .tag, .space, .name });
        if (tag in .{ .title, .textarea }) self.tokens.raw_tag = "rcdata"
        else if (tag in .{ .style, .xmp, .iframe, .noembed, .noframes, .script, .plaintext }
                or (tag == .noscript and self.opts.scripting)) {
            self.tokens.raw_tag = "plaintext";
        }
        const root = mem.new(self.a, Node{ .kind = .element, .tag = .html, .name = "html" });
        self.doc.append(root);
        self.open.push(root);
        if (tag == .template) self.templates.push(.in_template);
        if (tag == .form) self.form = self.context;
        self.reset_mode();
    }

    // ---------------------------------------------------------------- 开着的元素

    fn top(self: *const Parser) *Node { return self.open.last() ?? self.doc; }

    // 片段最外层时算它写在里面的那个
    fn current(self: *const Parser) ?*Node {
        if (self.open.items.len == 1) if (self.context) |c| return c;
        return self.open.last();
    }

    fn last_open(self: *const Parser, tag: Tag) ?usize {
        var i = self.open.items.len;
        while (i > 0) { i -= 1; if (self.open.items[i].tag == tag) return i; }
        return null;
    }

    fn has_template(self: *const Parser) bool { return self.last_open(.template) != null; }

    // scope 这一片里最近的一个 tags 在第几
    fn in_scope(self: *const Parser, scope: Scope, tags: []const Tag) ?usize {
        var i = self.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = self.open.items[i];
            if (tags.contains(n.tag)) return i;
            const wall = if (n.space != .html) scope != .table and is_special(n)
                else if (scope == .table) n.tag in .{ .html, .table, .template }
                else n.tag in .{ .applet, .caption, .html, .table, .td, .th, .marquee, .object, .template, .select }
                or (scope == .list_item and n.tag in .{ .ol, .ul }) or (scope == .button and n.tag == .button);
            if (wall) return null;
        }
        return null;
    }

    fn has(self: *const Parser, scope: Scope, tag: Tag) bool { return self.in_scope(scope, &.{tag}) != null; }

    // 关掉这一片里最近的那个（连它里面开着的）
    @discardable
    fn close(self: *Parser, scope: Scope, tags: []const Tag) bool {
        const i = self.in_scope(scope, tags) ?? return false;
        self.open.truncate(i);
        return true;
    }

    fn close_p(self: *Parser) void { self.close(.button, &.{ .p }); }

    // 退到 tags 里的哪个
    fn back_to_any(self: *Parser, tags: []const Tag) void {
        while (self.open.items.len > 1 and !tags.contains(self.top().tag)) { self.open.pop(); }
    }

    fn back_to_table(self: *Parser) void { self.back_to_any(&.{ .table, .template, .html }); }
    fn back_to_body(self: *Parser) void { self.back_to_any(&.{ .tbody, .tfoot, .thead, .template, .html }); }
    fn back_to_row(self: *Parser) void { self.back_to_any(&.{ .tr, .template, .html }); }

    // 不写也能关的：</li>、</p>、</option>……
    fn close_implied(self: *Parser, except: Tag = .other) void {
        while (self.top().tag in .{ .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc }
                and self.top().tag != except) {
            self.open.pop();
        }
    }

    // ---------------------------------------------------------------- 放进树里

    fn element(self: *Parser, space: Space = .html) *Node {
        return mem.new(self.a, Node{
            .kind = .element, .tag = if (space == .html) self.tag else .other, .space, .name = self.tok.name,
            .attrs = self.tok.attrs
        });
    }

    // 眼前的标签放进去、进到它里面
    @discardable
    fn enter(self: *Parser) *Node {
        const n = self.element();
        self.place(n);
        self.open.push(n);
        return n;
    }

    // 没有里面的：<br>、<img>
    fn leaf(self: *Parser) void { self.place(self.element()); }

    fn comment(self: *Parser, parent: ?*Node = null) bool {
        (parent ?? self.top()).append(mem.new(self.a, Node{ .kind = .comment, .data = self.tok.data }));
        return true;
    }

    // 里面都是字的：<title>、<script>、<style>
    @discardable
    fn enter_raw(self: *Parser) bool {
        self.enter();
        self.tokens.raw_tag = self.tok.name;
        self.back_to = self.mode;
        self.mode = .text;
        return true;
    }

    fn is_raw(self: *const Parser, tag: Tag) bool {
        return tag in .{ .iframe, .noembed, .noframes, .plaintext, .script, .style, .textarea, .title, .xmp }
            or (tag == .noscript and self.opts.scripting);
    }

    fn text(self: *Parser, s: []const u8) void {
        if (s.len == 0) return;
        self.place(null, s);
    }

    // 放在眼前这个的最后；表格里放错地方的挪到表格前面
    fn place(self: *Parser, node: ?*Node, words: []const u8 = "") void {
        const top = self.top();
        const at = if (self.fostering and top.tag in .{ .table, .tbody, .tfoot, .thead, .tr }) self.foster_place()
            else Place{ .parent = top };
        const .{ .parent = parent, .before = before } = at;
        if (node) |n| { parent.insert(n, before); return; }
        const near = if (before) |b| b.prev else parent.last;
        if (near) |t| if (t.kind == .text) { self.grow(t, words); return; };
        parent.insert(mem.new(self.a, Node{ .kind = .text, .data = words }), before);
    }

    const Place = struct { parent: *Node, before: ?*Node = null };

    // 表格里放错地方的该去哪：表格前面
    fn foster_place(self: *const Parser) Place {
        const open = self.open.items;
        const table = self.last_open(.table);
        if (self.last_open(.template)) |t| if (table == null or t > table) return .{ .parent = open[t] };
        const i = table ?? return .{ .parent = open[0] };
        return if (open[i].parent) |p| .{ .parent = p, .before = open[i] } else .{ .parent = open[i - 1] };
    }

    // 接在一段字后面：头一次接时才拷出来
    fn grow(self: *Parser, t: *Node, words: []const u8) void {
        const list = self.growing.get_or_put(self.a, t, List(u8).init(self.a));
        if (list.items.len == 0) list.append_slice(t.data);
        list.append_slice(words);
    }

    // 开头的空白照放、剩下的留着；全是空白时 true
    fn leading_space(self: *Parser) bool {
        const rest = self.tok.data.trim_start(" \t\n\r\x0c");
        self.text(self.tok.data[0 .. self.tok.data.len - rest.len]);
        self.tok.data = rest;
        return rest.len == 0;
    }

    fn drop_space(self: *Parser) bool {
        self.tok.data = self.tok.data.trim_start(" \t\n\r\x0c");
        return self.tok.data.len == 0;
    }

    fn only_space(self: *Parser) bool {
        var out = List(u8).init(self.a);
        for c in self.tok.data { if (is_space(c)) out.push(c); }
        self.tok.data = out.items;
        return out.items.len != 0;
    }

    // ---------------------------------------------------------------- 开着的 <b>、<a>

    fn enter_style(self: *Parser) void {
        const n = self.enter();
        var same: usize = 0;
        var i = self.styles.items.len;
        while (i > 0) { // 一模一样的只留三个
            i -= 1;
            const x = self.styles.items[i] ?? break;
            if (x.tag != n.tag or !same_attrs(x.attrs, n.attrs)) continue;
            same += 1;
            if (same == 3) { self.styles.remove(i); break; }
        }
        self.styles.push(n);
    }

    fn forget_styles(self: *Parser) void {
        while (self.styles.pop()) |x| { if (x == null) return; }
    }

    // 上一段没关的 <b>、<i> 在这一段接着：补一份
    fn remake_styles(self: *Parser) void {
        const all = self.styles.items;
        if (all.len == 0) return;
        const newest = all[all.len - 1] ?? return;
        if (self.open.items.contains(newest) or self.open.items.len >= max_depth) return;
        var i = all.len;
        while (i > 0) : (i -= 1) {
            const x = all[i - 1] ?? break;
            if (self.open.items.contains(x)) break;
        }
        self.remade += all.len - i;
        if (self.remade > 20_000 + 8 * self.seen) { self.styles.clear(); return; }
        for *x in all[i..] {
            const n = x.*.!.twin(self.a);
            self.place(n);
            self.open.push(n);
            x.* = n;
        }
    }

    // </b>：标准里叫“收养”的那一套（13.2.6.4.7），<b><p>字</b>字</p> 这样交叉着的理顺
    fn close_style(self: *Parser, tag: Tag, name: []const u8) void {
        if (self.top().tag == tag and !self.styles.items.contains(self.top())) { self.open.pop(); return; }
        for _ in [0..8) {
            const at = self.last_style(tag) ?? return self.close_any(tag, name);
            const style = self.styles.items[at].!;
            const deep = self.open.items.index_of(style) ?? { self.styles.remove(at); return; };
            if (!self.has(.default, tag)) return;
            // 它里面最外层的一块（段落、格子……）；没有的话关掉就完了
            var far = deep + 1;
            while (far < self.open.items.len and !is_special(self.open.items[far])) { far += 1; }
            if (far == self.open.items.len) {
                self.open.truncate(deep);
                self.styles.remove(at);
                return;
            }
            const block = self.open.items[far];
            const outer = self.open.items[deep - 1];
            var mark = at; // 新的放在 styles 的第几
            var last = block;
            var x = far;
            var steps: usize = 0;
            while (true) {
                steps += 1;
                x -= 1;
                const n = self.open.items[x];
                if (n == style) break;
                var k = self.styles.items.index_of(n);
                if (steps > 3) if (k) |i| {
                    self.styles.remove(i);
                    if (i <= mark) mark -= 1;
                    k = null;
                }
                const i = k ?? { self.open.remove(x); continue; };
                const copy = n.twin(self.a);
                self.styles.items[i] = copy;
                self.open.items[x] = copy;
                if (last == block) mark = i + 1;
                copy.append(last);
                last = copy;
            }
            last.remove();
            const to = if (outer.tag in .{ .table, .tbody, .tfoot, .thead, .tr }) self.foster_place()
                else Place{ .parent = outer };
            to.parent.insert(last, to.before);
            const copy = style.twin(self.a);
            while (block.first) |n| { copy.append(n); }
            block.append(copy);
            const old = self.styles.items.index_of(style);
            if (old) |i| { self.styles.remove(i); if (i < mark) mark -= 1; }
            self.styles.insert(mark, copy);
            self.open.remove(self.open.items.index_of(style).!);
            self.open.insert(self.open.items.index_of(block).! + 1, copy);
        }
    }

    // 最近的一个 tag，不越过格子
    fn last_style(self: *const Parser, tag: Tag) ?usize {
        var i = self.styles.items.len;
        while (i > 0) {
            i -= 1;
            const x = self.styles.items[i] ?? return null;
            if (x.tag == tag) return i;
        }
        return null;
    }

    // 别的 </名字>：往外找同名的，碰到段落、格子这样的就算了
    fn close_any(self: *Parser, tag: Tag, name: []const u8) void {
        var i = self.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = self.open.items[i];
            if (n.space == .html and n.tag == tag and (tag != .other or n.name == name)) {
                self.open.truncate(i);
                return;
            }
            if (is_special(n)) return;
        }
    }

    // ---------------------------------------------------------------- 一步

    fn step(self: *Parser) void {
        while (!(if (self.in_foreign()) self.foreign() else self.rules(self.mode))) {}
    }

    // 当成先写了一个 <tag>（或者 </tag>）
    fn imply(self: *Parser, event: Event, tag: Tag) void {
        const was = .{ self.event, self.tag, self.tok };
        self.event = event;
        self.tag = tag;
        self.tok = .{ .kind = if (event == .start) .start else .end, .name = #tag_name(tag) };
        self.step();
        .{ self.event, self.tag, self.tok } = was;
    }

    fn rules(self: *Parser, mode: Mode) bool {
        return switch (mode) {
            .initial => self.initial(),
            .before_html => self.before_html(),
            .before_head => self.before_head(),
            .in_head => self.in_head(),
            .in_head_noscript => self.in_head_noscript(),
            .after_head => self.after_head(),
            .in_body => self.in_body(),
            .text => self.in_text(),
            .in_table => self.in_table(),
            .in_caption => self.in_caption(),
            .in_column_group => self.in_column_group(),
            .in_table_body => self.in_table_body(),
            .in_row => self.in_row(),
            .in_cell => self.in_cell(),
            .in_template => self.in_template(),
            .after_body => self.after_body(),
            .in_frameset => self.in_frameset(),
            .after_frameset => self.after_frameset(),
            .after_after_body => self.after_after_body(),
            .after_after_frameset => self.after_after_frameset(),
        };
    }

    fn reset_mode(self: *Parser) void {
        var i = self.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = if (i == 0) self.context ?? self.open.items[0] else self.open.items[i];
            self.mode = switch (n.tag) {
                .td, .th => if (i == 0) continue else .in_cell,
                .tr => .in_row,
                .tbody, .thead, .tfoot => .in_table_body,
                .caption => .in_caption,
                .colgroup => .in_column_group,
                .table => .in_table,
                .template => self.templates.last().!,
                .head => if (i == 0) continue else .in_head,
                .body => .in_body,
                .frameset => .in_frameset,
                .html => if (self.head == null) .before_head else .after_head,
                else => continue
            };
            return;
        }
        self.mode = .in_body;
    }

    // 这个要照 svg、math 里的规矩办吗
    fn in_foreign(self: *const Parser) bool {
        const n = self.current() ?? return false;
        if (n.space == .html or self.event == .eof) return false;
        const inside = self.event == .start or self.event == .text;
        if (is_math_text(n) and inside and !(self.event == .start and self.tag in .{ .mglyph, .malignmark }))
            return false;
        if (n.space == .math and n.name == "annotation-xml" and self.event == .start and self.tag == .svg) return false;
        return !(is_html_point(n) and inside);
    }

    // ---------------------------------------------------------------- 文档开头

    fn initial(self: *Parser) bool {
        switch (self.event) {
            .text => { if (self.drop_space()) return true; },
            .comment => return self.comment(self.doc),
            .doctype => {
                self.doc.append(mem.new(self.a, Node{
                    .kind = .doctype,
                    .name = self.tok.name,
                    .attrs = self.tok.attrs
                }));
                self.quirks = is_quirky(&self.tok);
                self.mode = .before_html;
                return true;
            },
            else => {},
        }
        self.quirks = true;
        self.mode = .before_html;
        return false;
    }

    fn before_html(self: *Parser) bool {
        switch (self.event) {
            .doctype => return true,
            .text => { if (self.drop_space()) return true; },
            .comment => return self.comment(self.doc),
            .start => {
                if (self.tag == .html) { self.enter(); self.mode = .before_head; return true; }
            },
            .end => { if (self.tag not in .{ .head, .body, .html, .br }) return true; },
            .eof => {},
        }
        self.imply(.start, .html);
        return false;
    }

    fn before_head(self: *Parser) bool {
        switch (self.event) {
            .doctype => return true,
            .text => { if (self.drop_space()) return true; },
            .comment => return self.comment(),
            .start => {
                if (self.tag == .html) return self.in_body();
                if (self.tag == .head) { self.head = self.enter(); self.mode = .in_head; return true; }
            },
            .end => { if (self.tag not in .{ .head, .body, .html, .br }) return true; },
            .eof => {},
        }
        self.imply(.start, .head);
        return false;
    }

    @discardable
    fn in_head(self: *Parser) bool {
        switch (self.event) {
            .doctype => return true,
            .text => { if (self.leading_space()) return true; },
            .comment => return self.comment(),
            .start => switch (self.tag) {
                .html => return self.in_body(),
                .head => return true,
                .base, .basefont, .bgsound, .link, .meta => { self.leaf(); return true; },
                .title, .script, .noframes, .style => return self.enter_raw(),
                .noscript => {
                    if (self.opts.scripting) return self.enter_raw();
                    self.enter();
                    self.mode = .in_head_noscript;
                    return true;
                },
                .template => {
                    self.enter();
                    self.styles.push(null);
                    self.frameset_ok = false;
                    self.mode = .in_template;
                    self.templates.push(.in_template);
                    return true;
                },
                else => {},
            },
            .end => switch (self.tag) {
                .head => { self.open.pop(); self.mode = .after_head; return true; },
                .template => { self.close_template(); return true; },
                .body, .html, .br => {},
                else => return true,
            },
            .eof => {},
        }
        self.open.pop(); // <head> 到此为止
        self.mode = .after_head;
        return false;
    }

    fn close_template(self: *Parser) void {
        const at = self.last_open(.template) ?? return;
        self.open.truncate(at);
        self.forget_styles();
        self.templates.pop();
        self.reset_mode();
    }

    fn in_head_noscript(self: *Parser) bool {
        switch (self.event) {
            .doctype => return true,
            .comment => return self.in_head(),
            .text => { if (self.leading_space()) return true; },
            .start => switch (self.tag) {
                .html => return self.in_body(),
                .basefont, .bgsound, .link, .meta, .noframes, .style => return self.in_head(),
                .head, .noscript => return true,
                else => {},
            },
            .end => { if (self.tag not in .{ .noscript, .br }) return true; },
            .eof => {},
        }
        self.open.pop();
        self.mode = .in_head;
        return self.event == .end and self.tag == .noscript;
    }

    fn after_head(self: *Parser) bool {
        switch (self.event) {
            .doctype => return true,
            .text => { if (self.leading_space()) return true; },
            .comment => return self.comment(),
            .start => switch (self.tag) {
                .html => return self.in_body(),
                .head => return true,
                .body => { self.enter(); self.frameset_ok = false; self.mode = .in_body; return true; },
                .frameset => { self.enter(); self.mode = .in_frameset; return true; },
                .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => { // 漏在外面的还放回 <head> 里
                    const head = self.head.!;
                    self.open.push(head);
                    self.in_head();
                    if (self.open.items.index_of(head)) |i| self.open.remove(i);
                    return true;
                },
                else => {},
            },
            .end => {
                if (self.tag == .template) return self.in_head();
                if (self.tag not in .{ .body, .html, .br }) return true;
            },
            .eof => {},
        }
        const ok = self.event != .eof or self.frameset_ok;
        self.imply(.start, .body);
        self.frameset_ok = ok;
        return false;
    }

    // ---------------------------------------------------------------- 正文

    fn in_body(self: *Parser) bool {
        switch (self.event) {
            .text => {
                if (self.tok.data.index_of_byte(0) != null) self.tok.data = self.tok.data.replace(self.a, "\0", "");
                if (self.tok.data.len == 0) return true;
                self.remake_styles();
                self.text(self.tok.data);
                if (self.frameset_ok and !self.tok.data.all(is_space)) self.frameset_ok = false;
                return true;
            },
            .comment => return self.comment(),
            .doctype => return true,
            .start => return self.body_start(),
            .end => return self.body_end(),
            .eof => {
                if (self.templates.items.len == 0) return true;
                return self.in_template();
            },
        }
    }

    fn body_start(self: *Parser) bool {
        switch (self.tag) {
            .html => { if (!self.has_template()) self.add_attrs(self.open.items[0]); },
            .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => return self.in_head(),
            .body => {
                const open = self.open.items;
                if (open.len < 2 or open[1].tag != .body or self.has_template()) return true;
                self.frameset_ok = false;
                self.add_attrs(open[1]);
            },
            .frameset => {
                const open = self.open.items;
                if (!self.frameset_ok or open.len < 2 or open[1].tag != .body) return true;
                open[1].remove();
                self.open.truncate(1);
                self.enter();
                self.mode = .in_frameset;
            },
            .address, .article, .aside, .blockquote, .center, .details, .dialog, .dir, .div, .dl, .fieldset,
            .figcaption, .figure,
            .footer, .header, .hgroup, .main, .menu, .nav, .ol, .p, .search, .section, .summary, .ul => {
                self.close_p();
                self.enter();
            },
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                self.close_p();
                if (self.top().tag in .{ .h1, .h2, .h3, .h4, .h5, .h6 }) self.open.pop();
                self.enter();
            },
            .pre, .listing => {
                self.close_p();
                self.enter();
                self.skip_newline = true;
                self.frameset_ok = false;
            },
            .form => {
                const template = self.has_template();
                if (self.form != null and !template) return true;
                self.close_p();
                const n = self.enter();
                if (!template) self.form = n;
            },
            .li, .dd, .dt => {
                self.frameset_ok = false;
                var i = self.open.items.len;
                while (i > 0) {
                    i -= 1;
                    const n = self.open.items[i];
                    if (if (self.tag == .li) n.tag == .li else n.tag in .{ .dd, .dt }) { // 上一条没关：替它关
                        self.close_implied(n.tag);
                        self.open.truncate(i);
                        break;
                    }
                    if (is_special(n) and n.tag not in .{ .address, .div, .p }) break;
                }
                self.close_p();
                self.enter();
            },
            .plaintext => { self.close_p(); self.enter(); self.tokens.raw_tag = "plaintext"; },
            .button => {
                if (self.has(.default, .button)) { self.close_implied(); self.close(.default, &.{ .button }); }
                self.remake_styles();
                self.enter();
                self.frameset_ok = false;
            },
            .a => {
                if (self.last_style(.a)) |i| {
                    const old = self.styles.items[i].!;
                    self.close_style(.a, "a");
                    if (self.open.items.index_of(old)) |k| self.open.remove(k);
                    if (self.styles.items.index_of(old)) |k| self.styles.remove(k);
                }
                self.remake_styles();
                self.enter_style();
            },
            .b, .big, .code, .em, .font, .i, .s, .small, .strike, .strong, .tt, .u => {
                self.remake_styles();
                self.enter_style();
            },
            .nobr => {
                self.remake_styles();
                if (self.has(.default, .nobr)) { self.close_style(.nobr, "nobr"); self.remake_styles(); }
                self.enter_style();
            },
            .applet, .marquee, .object => {
                self.remake_styles();
                self.enter();
                self.styles.push(null);
                self.frameset_ok = false;
            },
            .table => {
                if (!self.quirks) self.close_p();
                self.enter();
                self.frameset_ok = false;
                self.mode = .in_table;
            },
            .area, .br, .embed, .img, .keygen, .wbr => {
                self.remake_styles();
                self.leaf();
                self.frameset_ok = false;
            },
            .input => {
                if (self.context) |c| if (c.tag == .select) return true;
                self.close(.default, &.{ .select });
                self.remake_styles();
                self.leaf();
                if (!self.is_hidden_input()) self.frameset_ok = false;
            },
            .param, .source, .track => self.leaf(),
            .hr => {
                self.close_p();
                if (self.has(.default, .select)) self.close_implied();
                self.leaf();
                self.frameset_ok = false;
            },
            .image => { self.tag = .img; self.tok.name = "img"; return false; },
            .textarea => { self.enter_raw(); self.skip_newline = true; self.frameset_ok = false; },
            .xmp => {
                self.close_p();
                self.remake_styles();
                self.frameset_ok = false;
                return self.enter_raw();
            },
            .iframe => { self.frameset_ok = false; return self.enter_raw(); },
            .noembed => return self.enter_raw(),
            .noscript => {
                if (self.opts.scripting) return self.enter_raw();
                self.remake_styles();
                self.enter();
            },
            .select => {
                if (self.context) |c| if (c.tag == .select) return true;
                if (self.close(.default, &.{ .select })) return true; // 又写了一遍 <select>：当成 </select>
                self.remake_styles();
                self.enter();
                self.frameset_ok = false;
            },
            .option, .optgroup => {
                if (self.has(.default, .select)) self.close_implied(if (self.tag == .option) .optgroup else .other)
                else if (self.top().tag == .option) self.open.pop();
                self.remake_styles();
                self.enter();
            },
            .rb, .rtc => { if (self.has(.default, .ruby)) self.close_implied(); self.enter(); },
            .rp, .rt => { if (self.has(.default, .ruby)) self.close_implied(.rtc); self.enter(); },
            .math, .svg => {
                self.remake_styles();
                self.enter_foreign(if (self.tag == .svg) .svg else .math);
            },
            .caption, .col, .colgroup, .frame, .head, .tbody, .td, .tfoot, .th, .thead, .tr => {},
            else => { self.remake_styles(); self.enter(); },
        }
        return true;
    }

    fn body_end(self: *Parser) bool {
        switch (self.tag) {
            .body, .html => {
                if (!self.has(.default, .body)) return true;
                self.mode = .after_body;
                return self.tag == .body;
            },
            .address, .article, .aside, .blockquote, .button, .center, .details, .dialog, .dir, .div, .dl, .fieldset,
            .figcaption, .figure,
            .footer, .header, .hgroup, .listing, .main, .menu, .nav, .ol, .pre, .search, .section, .select, .summary,
            .ul => {
                self.close(.default, &.{self.tag});
            },
            .form => {
                if (self.has_template()) { self.close(.default, &.{ .form }); return true; }
                const n = self.form ?? return true;
                self.form = null;
                const i = self.in_scope(.default, &.{ .form }) ?? return true;
                if (self.open.items[i] != n) return true;
                self.close_implied();
                if (self.open.items.index_of(n)) |k| self.open.remove(k);
            },
            .p => {
                if (!self.has(.button, .p)) self.imply(.start, .p);
                self.close_p();
            },
            .li => self.close(.list_item, &.{ .li }),
            .dd, .dt => self.close(.default, &.{self.tag}),
            .h1, .h2, .h3, .h4, .h5, .h6 => self.close(.default, &.{ .h1, .h2, .h3, .h4, .h5, .h6 }),
            .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => self.close_style(
                self.tag, self.tok.name
            ),
            .applet, .marquee, .object => { if (self.close(.default, &.{self.tag})) self.forget_styles(); },
            .br => { self.event = .start; self.tok.attrs = &.{}; return false; },
            .template => return self.in_head(),
            else => self.close_any(self.tag, self.tok.name),
        }
        return true;
    }

    fn in_text(self: *Parser) bool {
        if (self.event == .text) { self.text(self.tok.data); return true; }
        self.open.pop();
        self.mode = self.back_to;
        return self.event == .end;
    }

    // ---------------------------------------------------------------- 表格

    fn in_table(self: *Parser) bool {
        switch (self.event) {
            .text => {
                if (self.top().tag in .{ .table, .tbody, .tfoot, .thead, .tr }) {
                    if (self.tok.data.index_of_byte(0) != null) self.tok.data = self.tok.data.replace(self.a, "\0", "");
                    if (self.tok.data.all(is_space)) { self.text(self.tok.data); return true; }
                }
            },
            .comment => return self.comment(),
            .doctype => return true,
            .start => switch (self.tag) {
                .caption => {
                    self.back_to_table();
                    self.styles.push(null);
                    self.enter();
                    self.mode = .in_caption;
                    return true;
                },
                .colgroup => { self.back_to_table(); self.enter(); self.mode = .in_column_group; return true; },
                .col => { self.imply(.start, .colgroup); return false; },
                .tbody, .tfoot, .thead => {
                    self.back_to_table();
                    self.enter();
                    self.mode = .in_table_body;
                    return true;
                },
                .td, .th, .tr => { self.imply(.start, .tbody); return false; },
                .table => {
                    if (!self.close(.table, &.{ .table })) return true;
                    self.reset_mode();
                    return false;
                },
                .style, .script, .template => return self.in_head(),
                .input => { if (self.is_hidden_input()) { self.leaf(); return true; } },
                .form => {
                    if (self.form != null or self.has_template()) return true;
                    self.form = self.enter();
                    self.open.pop();
                    return true;
                },
                else => {},
            },
            .end => switch (self.tag) {
                .table => {
                    if (self.close(.table, &.{ .table })) self.reset_mode();
                    return true;
                },
                .body, .caption, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return true,
                .template => return self.in_head(),
                else => {},
            },
            .eof => return self.in_body(),
        }
        self.fostering = true;
        defer self.fostering = false;
        return self.in_body();
    }

    fn in_caption(self: *Parser) bool {
        const out = self.event == .start
            and self.tag in .{ .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr };
        if (out or (self.event == .end and self.tag in .{ .caption, .table })) {
            if (!self.close(.table, &.{ .caption })) return true;
            self.forget_styles();
            self.mode = .in_table;
            return self.event == .end and self.tag == .caption;
        }
        if (self.event == .end and self.tag in .{
            .body, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr
        })
            return true;
        return self.in_body();
    }

    fn in_column_group(self: *Parser) bool {
        switch (self.event) {
            .text => { if (self.leading_space()) return true; },
            .comment => return self.comment(),
            .doctype => return true,
            .start => switch (self.tag) {
                .html => return self.in_body(),
                .col => { self.leaf(); return true; },
                .template => return self.in_head(),
                else => {},
            },
            .end => switch (self.tag) {
                .colgroup => {
                    if (self.top().tag == .colgroup) { self.open.pop(); self.mode = .in_table; }
                    return true;
                },
                .col => return true,
                .template => return self.in_head(),
                else => {},
            },
            .eof => return self.in_body(),
        }
        if (self.top().tag != .colgroup) return true;
        self.open.pop();
        self.mode = .in_table;
        return false;
    }

    fn in_table_body(self: *Parser) bool {
        if (self.event == .start) switch (self.tag) {
            .tr => { self.back_to_body(); self.enter(); self.mode = .in_row; return true; },
            .td, .th => { self.imply(.start, .tr); return false; },
            .caption, .col, .colgroup, .tbody, .tfoot, .thead => return self.leave_body(),
            else => {},
        };
        if (self.event == .end) switch (self.tag) {
            .tbody, .tfoot, .thead => {
                if (!self.has(.table, self.tag)) return true;
                self.back_to_body();
                self.open.pop();
                self.mode = .in_table;
                return true;
            },
            .table => return self.leave_body(),
            .body, .caption, .col, .colgroup, .html, .td, .th, .tr => return true,
            else => {},
        };
        return self.in_table();
    }

    fn leave_body(self: *Parser) bool {
        if (self.in_scope(.table, &.{ .tbody, .thead, .tfoot }) == null) return true;
        self.back_to_body();
        self.open.pop();
        self.mode = .in_table;
        return false;
    }

    fn in_row(self: *Parser) bool {
        if (self.event == .start) switch (self.tag) {
            .td, .th => {
                self.back_to_row();
                self.enter();
                self.styles.push(null);
                self.mode = .in_cell;
                return true;
            },
            .caption, .col, .colgroup, .tbody, .tfoot, .thead, .tr => return !self.leave_row(),
            else => {},
        };
        if (self.event == .end) switch (self.tag) {
            .tr => { self.leave_row(); return true; },
            .table => return !self.leave_row(),
            .tbody, .tfoot, .thead => return !(self.has(.table, self.tag) and self.leave_row()),
            .body, .caption, .col, .colgroup, .html, .td, .th => return true,
            else => {},
        };
        return self.in_table();
    }

    @discardable
    fn leave_row(self: *Parser) bool {
        if (!self.has(.table, .tr)) return false;
        self.back_to_row();
        self.open.pop();
        self.mode = .in_table_body;
        return true;
    }

    fn in_cell(self: *Parser) bool {
        if (self.event == .start and self.tag in .{
            .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr
        }) {
            return !self.leave_cell(&.{ .td, .th });
        }
        if (self.event == .end) switch (self.tag) {
            .td, .th => { self.leave_cell(&.{self.tag}); return true; },
            .body, .caption, .col, .colgroup, .html => return true,
            .table, .tbody, .tfoot, .thead, .tr => return !(self.has(.table, self.tag)
                and self.leave_cell(&.{ .td, .th })),
            else => {},
        };
        return self.in_body();
    }

    @discardable
    fn leave_cell(self: *Parser, tags: []const Tag) bool {
        if (!self.close(.table, tags)) return false;
        self.forget_styles();
        self.mode = .in_row;
        return true;
    }

    // ---------------------------------------------------------------- <template>、正文以后、框架

    fn in_template(self: *Parser) bool {
        const next: Mode = switch (self.event) {
            .text, .comment, .doctype => return self.in_body(),
            .start => switch (self.tag) {
                .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => return self.in_head(),
                .caption, .colgroup, .tbody, .tfoot, .thead => .in_table,
                .col => .in_column_group,
                .tr => .in_table_body,
                .td, .th => .in_row,
                else => .in_body
            },
            .end => return if (self.tag == .template) self.in_head() else true,
            .eof => {
                if (!self.has_template()) return true;
                self.close_template();
                return false;
            },
        };
        self.templates.items[self.templates.items.len - 1] = next;
        self.mode = next;
        return false;
    }

    fn after_body(self: *Parser) bool {
        switch (self.event) {
            .eof, .doctype => return true,
            .text => { if (self.tok.data.all(is_space)) return self.in_body(); },
            .comment => return self.comment(self.open.items[0]),
            .start => { if (self.tag == .html) return self.in_body(); },
            .end => {
                if (self.tag == .html) { if (self.context == null) self.mode = .after_after_body; return true; }
            },
        }
        self.mode = .in_body;
        return false;
    }

    fn in_frameset(self: *Parser) bool {
        switch (self.event) {
            .text => { if (self.only_space()) self.text(self.tok.data); },
            .comment => return self.comment(),
            .start => switch (self.tag) {
                .html => return self.in_body(),
                .frameset => self.enter(),
                .frame => self.leaf(),
                .noframes => return self.in_head(),
                else => {},
            },
            .end => {
                if (self.tag != .frameset or self.top().tag == .html) return true;
                self.open.pop();
                if (self.context == null and self.top().tag != .frameset) self.mode = .after_frameset;
            },
            else => {},
        }
        return true;
    }

    fn after_frameset(self: *Parser) bool {
        switch (self.event) {
            .text => { if (self.only_space()) self.text(self.tok.data); },
            .comment => return self.comment(),
            .start => {
                if (self.tag == .html) return self.in_body();
                if (self.tag == .noframes) return self.in_head();
            },
            .end => { if (self.tag == .html) self.mode = .after_after_frameset; },
            else => {},
        }
        return true;
    }

    fn after_after_body(self: *Parser) bool {
        switch (self.event) {
            .eof => return true,
            .text => { if (self.tok.data.all(is_space)) return self.in_body(); },
            .comment => return self.comment(self.doc),
            .doctype => return self.in_body(),
            .start => { if (self.tag == .html) return self.in_body(); },
            .end => {},
        }
        self.mode = .in_body;
        return false;
    }

    fn after_after_frameset(self: *Parser) bool {
        switch (self.event) {
            .comment => return self.comment(self.doc),
            .text => { if (self.only_space()) return self.in_body(); },
            .doctype => return self.in_body(),
            .start => {
                if (self.tag == .html) return self.in_body();
                if (self.tag == .noframes) return self.in_head();
            },
            else => {},
        }
        return true;
    }

    // ---------------------------------------------------------------- <svg>、<math> 里面

    fn foreign(self: *Parser) bool {
        switch (self.event) {
            .text => {
                if (!self.tok.data.all(|c| => is_space(c) or c == 0)) self.frameset_ok = false;
                self.text(if (self.tok.data.index_of_byte(0) == null) self.tok.data
                    else self.tok.data.replace(self.a, "\0", "\u{fffd}"));
            },
            .comment => return self.comment(),
            .start => {
                if (is_breakout(self.tag)
                        or (self.tag == .font and self.tok.attrs.any(|x| => x.name in .{ "color", "face", "size" }))) {
                    while (self.open.items.len > 1) { // 忘了关 </svg>：退到外面
                        const n = self.top();
                        if (n.space == .html or is_html_point(n) or is_math_text(n)) break;
                        self.open.pop();
                    }
                    return self.rules(self.mode);
                }
                self.enter_foreign(self.current().!.space);
            },
            .end => {
                if (self.tag in .{ .br, .p }) {
                    while (self.open.items.len > 1) {
                        const n = self.top();
                        if (n.space == .html or is_html_point(n) or is_math_text(n)) break;
                        self.open.pop();
                    }
                    return self.rules(self.mode);
                }
                var i = self.open.items.len;
                while (i > 0) {
                    i -= 1;
                    const n = self.open.items[i];
                    if (i != self.open.items.len - 1 and n.space == .html) return self.rules(self.mode);
                    if (i == 0) return true;
                    if (ascii.eql_ignore_case(n.name, self.tok.name)) { self.open.truncate(i); return true; }
                }
            },
            else => {},
        }
        return true;
    }

    fn enter_foreign(self: *Parser, space: Space) void {
        if (space == .svg) self.tok.name = in_camel(self.tok.name, svg_tags);
        for *x in self.tok.attrs {
            const at = x.name.index_of_byte(':') ?? {
                x.name = if (space == .svg) in_camel(x.name, svg_attrs)
                    else if (x.name == "definitionurl") "definitionURL"
                    else x.name;
                continue;
            };
            if (x.name in .{
                "xlink:actuate", "xlink:arcrole", "xlink:href", "xlink:role", "xlink:show", "xlink:title", "xlink:type",
                "xml:lang",
                "xml:space", "xmlns:xlink"
            }) { x.space = x.name[0..at]; x.name = x.name[at + 1 ..]; }
        }
        const n = self.element(space);
        self.place(n);
        if (!self.tok.closed) self.open.push(n);
    }

    fn is_hidden_input(self: *const Parser) bool {
        for x in self.tok.attrs { if (x.name == "type") return ascii.eql_ignore_case(x.value, "hidden"); }
        return false;
    }

    // 又写了一遍 <html>、<body>：没有的属性补上
    fn add_attrs(self: *Parser, n: *Node) void {
        if (n.attrs.len >= 256) return; // 一遍遍写 <html a1=1><html a2=1>……的不奉陪
        var all = List(Attr).from(self.a, n.attrs);
        for x in self.tok.attrs { if (!n.attrs.any(|y| => y.name == x.name)) all.push(x); }
        n.attrs = all.items;
    }
};

fn same_attrs(a: []const Attr, b: []const Attr) bool {
    if (a.len != b.len) return false;
    for x in a { if (!b.any(|y| => y.name == x.name and y.value == x.value and y.space == x.space)) return false; }
    return true;
}

// 关标签时不越过它的那些
fn is_special(n: *const Node) bool {
    return switch (n.space) {
        .html => n.tag in .{
            .address, .applet, .area, .article, .aside, .base, .basefont, .bgsound, .blockquote, .body, .br,
            .button, .caption, .center, .col, .colgroup, .dd, .details, .dir, .div, .dl, .dt, .embed, .fieldset,
            .figcaption, .figure, .footer, .form, .frame, .frameset, .h1, .h2, .h3, .h4, .h5, .h6, .head, .header,
            .hgroup, .hr, .html, .iframe, .img, .input, .keygen, .li, .link, .listing, .main, .marquee, .menu,
            .meta, .nav, .noembed, .noframes, .noscript, .object, .ol, .p, .param, .plaintext, .pre, .script,
            .section, .select, .source, .style, .summary, .table, .tbody, .td, .template, .textarea, .tfoot, .th,
            .thead, .title, .tr, .track, .ul, .wbr, .xmp
        },
        .svg => n.name in .{ "foreignObject", "desc", "title" },
        .math => n.name in .{ "mi", "mo", "mn", "ms", "mtext", "annotation-xml" }
    };
}

fn is_math_text(n: *const Node) bool { return n.space == .math and n.name in .{ "mi", "mo", "mn", "ms", "mtext" }; }

// svg、math 里能再写网页的地方
fn is_html_point(n: *const Node) bool {
    return switch (n.space) {
        .html => false,
        .svg => n.name in .{ "foreignObject", "desc", "title" },
        .math => {
            const kind = if (n.name == "annotation-xml") n.attr("encoding") ?? "" else "";
            return ascii.eql_ignore_case(kind, "text/html") or ascii.eql_ignore_case(kind, "application/xhtml+xml");
        }
    };
}

// 写在 <svg> 里也当网页的：忘了关 </svg>
fn is_breakout(tag: Tag) bool {
    return tag in .{
        .b, .big, .blockquote, .body, .br, .center, .code, .dd, .div, .dl, .dt, .em, .embed, .h1, .h2, .h3,
        .h4, .h5, .h6, .head, .hr, .i, .img, .li, .listing, .menu, .meta, .nobr, .ol, .p, .pre, .ruby, .s,
        .small, .span, .strong, .strike, .sub, .sup, .table, .tt, .u, .ul, .var
    };
}

fn in_camel(name: []const u8, all: []const u8) []const u8 {
    var it = all.split_whitespace();
    while (it.next()) |x| { if (ascii.eql_ignore_case(x, name)) return x; }
    return name;
}

const svg_tags =
    \\ altGlyph altGlyphDef altGlyphItem animateColor animateMotion animateTransform clipPath feBlend feColorMatrix
    \\ feComponentTransfer feComposite feConvolveMatrix feDiffuseLighting feDisplacementMap feDistantLight feFlood
    \\ feFuncA feFuncB feFuncG feFuncR feGaussianBlur feImage feMerge feMergeNode feMorphology feOffset
    \\ fePointLight feSpecularLighting feSpotLight feTile feTurbulence foreignObject glyphRef linearGradient
    \\ radialGradient textPath
;

const svg_attrs =
    \\ attributeName attributeType baseFrequency baseProfile calcMode clipPathUnits diffuseConstant edgeMode
    \\ filterUnits glyphRef gradientTransform gradientUnits kernelMatrix kernelUnitLength keyPoints keySplines
    \\ keyTimes lengthAdjust limitingConeAngle markerHeight markerUnits markerWidth maskContentUnits maskUnits
    \\ numOctaves pathLength patternContentUnits patternTransform patternUnits pointsAtX pointsAtY pointsAtZ
    \\ preserveAlpha preserveAspectRatio primitiveUnits refX refY repeatCount repeatDur requiredExtensions
    \\ requiredFeatures specularConstant specularExponent spreadMethod startOffset stdDeviation stitchTiles
    \\ surfaceScale systemLanguage tableValues targetX targetY textLength viewBox viewTarget xChannelSelector
    \\ yChannelSelector zoomAndPan
;

// 照老浏览器排版的那些 <!DOCTYPE（只影响 <p> 里能不能放 <table>）
fn is_quirky(t: *const Token) bool {
    if (t.closed or t.name != "html") return true;
    var public: ?[]const u8 = null;
    var system: ?[]const u8 = null;
    for x in t.attrs { if (x.name == "public") public = x.value else system = x.value; }
    if (system) |s|
        if (ascii.eql_ignore_case(s, "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd")) return true;
    const id = public ?? return false;
    for x in [_][]const u8{ "-//w3o//dtd w3 html strict 3.0//en//", "-/w3c/dtd html 4.0 transitional/en", "html" } {
        if (ascii.eql_ignore_case(id, x)) return true;
    }
    var it = quirky.split("\n");
    while (it.next()) |x| {
        const start = x.trim();
        if (id.len >= start.len and ascii.eql_ignore_case(id[0..start.len], start)) return true;
    }
    if (system != null) return false;
    for x in [_][]const u8{ "-//w3c//dtd html 4.01 frameset//", "-//w3c//dtd html 4.01 transitional//" } {
        if (id.len >= x.len and ascii.eql_ignore_case(id[0..x.len], x)) return true;
    }
    return false;
}

const quirky =
    \\ +//silmaril//dtd html pro v0r11 19970101//
    \\ -//advasoft ltd//dtd html 3.0 aswedit + extensions//
    \\ -//as//dtd html 3.0 aswedit + extensions//
    \\ -//ietf//dtd html 2.0 level 1//
    \\ -//ietf//dtd html 2.0 level 2//
    \\ -//ietf//dtd html 2.0 strict level 1//
    \\ -//ietf//dtd html 2.0 strict level 2//
    \\ -//ietf//dtd html 2.0 strict//
    \\ -//ietf//dtd html 2.0//
    \\ -//ietf//dtd html 2.1e//
    \\ -//ietf//dtd html 3.0//
    \\ -//ietf//dtd html 3.2 final//
    \\ -//ietf//dtd html 3.2//
    \\ -//ietf//dtd html 3//
    \\ -//ietf//dtd html level 0//
    \\ -//ietf//dtd html level 1//
    \\ -//ietf//dtd html level 2//
    \\ -//ietf//dtd html level 3//
    \\ -//ietf//dtd html strict level 0//
    \\ -//ietf//dtd html strict level 1//
    \\ -//ietf//dtd html strict level 2//
    \\ -//ietf//dtd html strict level 3//
    \\ -//ietf//dtd html strict//
    \\ -//ietf//dtd html//
    \\ -//metrius//dtd metrius presentational//
    \\ -//microsoft//dtd internet explorer 2.0 html strict//
    \\ -//microsoft//dtd internet explorer 2.0 html//
    \\ -//microsoft//dtd internet explorer 2.0 tables//
    \\ -//microsoft//dtd internet explorer 3.0 html strict//
    \\ -//microsoft//dtd internet explorer 3.0 html//
    \\ -//microsoft//dtd internet explorer 3.0 tables//
    \\ -//netscape comm. corp.//dtd html//
    \\ -//netscape comm. corp.//dtd strict html//
    \\ -//o'reilly and associates//dtd html 2.0//
    \\ -//o'reilly and associates//dtd html extended 1.0//
    \\ -//o'reilly and associates//dtd html extended relaxed 1.0//
    \\ -//softquad software//dtd hotmetal pro 6.0::19990601::extensions to html 4.0//
    \\ -//softquad//dtd hotmetal pro 4.0::19971010::extensions to html 4.0//
    \\ -//spyglass//dtd html 2.0 extended//
    \\ -//sq//dtd html 2.0 hotmetal + extensions//
    \\ -//sun microsystems corp.//dtd hotjava html//
    \\ -//sun microsystems corp.//dtd hotjava strict html//
    \\ -//w3c//dtd html 3 1995-03-24//
    \\ -//w3c//dtd html 3.2 draft//
    \\ -//w3c//dtd html 3.2 final//
    \\ -//w3c//dtd html 3.2//
    \\ -//w3c//dtd html 3.2s draft//
    \\ -//w3c//dtd html 4.0 frameset//
    \\ -//w3c//dtd html 4.0 transitional//
    \\ -//w3c//dtd html experimental 19960712//
    \\ -//w3c//dtd html experimental 970421//
    \\ -//w3c//dtd w3 html//
    \\ -//w3o//dtd w3 html 3.0//
    \\ -//webtechs//dtd mozilla html 2.0//
    \\ -//webtechs//dtd mozilla html//
;
