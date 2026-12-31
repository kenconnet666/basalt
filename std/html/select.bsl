// CSS 选择器：n.find("table.price > tr:nth-child(2n) td a[href^='/']")。写成一串小条，从右往左对：
// 先看这个元素像不像最右边那段，再沿着父亲、哥哥往左找。不分配内存；选择器写错了，字面量的编译时就报。
// 认的照 Selectors 4 里和浏览器状态无关的那些（没有 :hover、::before），多一个 :contains("字")。
// 样子参考了 Go 的 github.com/andybalholm/cascadia（BSD），拿它的用例对过。
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.text;
import std.core.text.ascii;
import .node.{Node};
import .token.{is_space};

const max_parts = 40;

const Op = enum(u8) {
    any, tag, id, class, attr, scope, root, empty, nth, is, not, has, contains, checked, disabled, enabled, link, lang,
    comb, // 两段之间：空格 > + ~
    alt, // 逗号隔开的一条到此为止；from 是它从哪起
};

const Part = struct {
    op: Op,
    how: u8 = 0, // attr：哪种比法；comb：哪种关系；nth：从后数、只数同名的、带 of
    fold: bool = false, // [type=x i]
    from: u8 = 0, // 括号里的从第几条起
    a: i32 = 0, // an+b
    b: i32 = 0,
    name: []const u8 = "",
    value: []const u8 = "",
};

const from_end: u8 = 1;
const same_type: u8 = 2;
const of_list: u8 = 4;

/// 读好的选择器。外面来的字用 try html.Selector.parse(s)，再 sel.find(n)、sel.all(n)；写在源码里的直接 n.find("…")
pub const Selector = struct {
    parts: [max_parts]Part = undefined,
    len: u8 = 0,

    /// s 要活得比它久（名字指着 s）
    @also_called("compile", "from_text", "init")
    pub fn parse(@checked(mistake) s: []const u8) !Selector {
        var r = Reader{ .s };
        try r.list(false, false);
        return r.out;
    }

    /// n 里面头一个
    pub fn find(self: *const Selector, n: *const Node) ?*Node { var it = self.all(n); return it.next(); }

    /// n 里面所有的，照文档的先后
    pub fn all(self: *const Selector, n: *const Node) All {
        return .{ .sel = self.*, .inside = n, .at = n.first, .look = .{ .scope = n } };
    }

    pub fn matches(self: *const Selector, n: *const Node) bool {
        var look = Look{ .scope = n };
        return look.fits(self, n);
    }
};

/// n.all("…") 给的：for x in n.all("a") { … }。边走边摘节点的先 to_slice
pub const All = struct {
    sel: Selector,
    inside: *const Node,
    at: ?*Node,
    look: Look,

    pub fn next(self: *All) ?*Node {
        while (self.at) |n| {
            self.at = n.after(self.inside);
            if (n.kind == .element and self.look.fits(&self.sel, n)) return n;
        }
        return null;
    }

    pub fn first(self: All) ?*Node { var x = self; return x.next(); }

    pub fn count(self: All) usize {
        var x = self;
        var n: usize = 0;
        while (x.next()) |_| { n += 1; }
        return n;
    }

    @also_called("collect", "to_list", "to_owned_slice")
    pub fn to_slice(self: All, a: mem.Allocator) []*Node {
        var x = self;
        var out = List(*Node).init(a);
        while (x.next()) |n| { out.push(n); }
        return out.to_owned_slice();
    }
};

/// 选择器写错了哪里；对的是 null
pub fn problem(s: []const u8) ?Wrong {
    var r = Reader{ .s };
    r.list(false, false) catch return .{ .at = r.at, .what = r.what };
    return null;
}

pub const Wrong = struct { at: usize, what: []const u8 };

pub fn mistake(s: []const u8) ?[]const u8 {
    #eval_quota(10_000_000);
    return if (problem(s)) |w| w.what else null;
}

// ---------------------------------------------------------------- 读

const Reader = struct {
    s: []const u8,
    at: usize = 0,
    out: Selector = .{},
    what: []const u8 = "",

    fn fail(self: *Reader, what: []const u8) anyerror { self.what = what; return error.bad_selector; }

    fn peek(self: *const Reader) u8 { return if (self.at < self.s.len) self.s[self.at] else 0; }

    fn skip(self: *Reader) bool {
        var spaced = false;
        while (true) { // /* 注释 */ 不算空白
            if (is_space(self.peek())) { self.at += 1; spaced = true; continue; }
            if (!self.s[self.at..].starts_with("/*")) return spaced;
            const n = self.s[self.at + 2 ..].index_of("*/") ?? return spaced;
            self.at += n + 4;
        }
    }

    fn eat(self: *Reader, c: u8) bool {
        if (self.peek() != c or self.at >= self.s.len) return false;
        self.at += 1;
        return true;
    }

    fn push(self: *Reader, p: Part) !void {
        if (self.out.len == max_parts) return self.fail("the selector is too long: 40 parts at most");
        self.out.parts[self.out.len] = p;
        self.out.len += 1;
    }

    // 逗号隔开的几条；inner：在括号里，到 ) 为止；relative：:has(> a) 里的，相对它自己
    fn list(self: *Reader, inner: bool, relative: bool) !void {
        while (true) {
            const from = self.out.len;
            _ = self.skip();
            if (relative) {
                try self.push(.{ .op = .scope });
                const c = self.peek();
                if (c in .{ '>', '+', '~' }) { self.at += 1; _ = self.skip(); }
                try self.push(.{ .op = .comb, .how = if (c in .{ '>', '+', '~' }) c else ' ' });
            }
            try self.complex();
            try self.push(.{ .op = .alt, .from });
            if (self.eat(',')) continue;
            if (inner and !self.eat(')')) return self.fail("a ')' is missing");
            if (!inner and self.at != self.s.len) return self.fail("a ')' without its '('");
            return;
        }
    }

    fn complex(self: *Reader) !void {
        while (true) {
            try self.compound();
            const spaced = self.skip();
            const c = self.peek();
            if (self.at >= self.s.len or c == ',' or c == ')') return;
            if (c in .{ '>', '+', '~' }) { self.at += 1; _ = self.skip(); }
            else if (!spaced)
                return self.fail(if (c == '|') "namespaces (svg|a) aren't supported: write the name alone"
                    else "this character can't be here in a selector");
            try self.push(.{ .op = .comb, .how = if (c in .{ '>', '+', '~' }) c else ' ' });
        }
    }

    // 一个元素自己的：a.x[href]:first-child。放的时候便宜的放在后面，对的时候从后往前，先看名字
    fn compound(self: *Reader) !void {
        var from = self.at;
        var cheap: [8]Part = undefined;
        var n: usize = 0;
        while (self.at < self.s.len) {
            const c = self.peek();
            const p: Part = switch (c) {
                '*' => .{ .op = .any },
                '#' => .{ .op = .id, .value = try self.name(1) },
                '.' => .{ .op = .class, .value = try self.name(1) },
                '[' => try self.attribute(),
                ':' => { try self.pseudo(); continue; },
                else => if (self.at != from or !starts_name(c)) break else .{ .op = .tag, .name = try self.name() }
            };
            if (c == '*') {
                if (self.at != from) return self.fail("'*' goes first: *.name");
                self.at += 1;
                if (self.eat('|')) { from = self.at; continue; } // *|a：哪儿的都行，就是 a
            }
            if (n < cheap.len) { cheap[n] = p; n += 1; } else try self.push(p);
        }
        if (self.at == from) return self.fail(if (self.at >= self.s.len) "a selector is missing at the end"
            else if (ascii.is_digit(self.peek())) "a tag name can't start with a digit"
            else "a tag, '.class', '#id', '[attribute]' or ':pseudo' goes here");
        while (n > 0) { n -= 1; try self.push(cheap[n]); }
    }

    // 名字：字母、数字、- _、非 ASCII、反斜杠转义（.sm\:flex）。留着原样，比的时候再解
    fn name(self: *Reader, after: usize = 0) ![]const u8 {
        self.at += after;
        const from = self.at;
        while (self.at < self.s.len) {
            const c = self.s[self.at];
            if (c == '\\' and self.at + 1 < self.s.len) { self.escape(); continue; }
            if (!(ascii.is_alnum(c) or c in .{ '-', '_' } or c >= 0x80)) break;
            self.at += 1;
        }
        const x = self.s[from..self.at];
        if (x.len == 0) return self.fail("a name goes here");
        if (ascii.is_digit(x[0]) or (x.len > 1 and x[0] == '-' and ascii.is_digit(x[1]))) {
            self.at = from;
            return self.fail("a name can't start with a digit in CSS: write [id='1a'] or [class~='1a']");
        }
        if (x == "-") return self.fail("'-' alone isn't a name");
        if (x.len > 200 and x.index_of_byte('\\') != null)
            return self.fail("a name with '\\' in it can have 200 bytes at most");
        return x;
    }

    // 反斜杠和它后面的：六个以内的十六进制加一个空白，或者一个字
    fn escape(self: *Reader) void {
        self.at += 1;
        const from = self.at;
        while (self.at < self.s.len and self.at < from + 6 and ascii.is_hex(self.s[self.at])) { self.at += 1; }
        if (self.at != from) { if (is_space(self.peek())) self.at += 1; return; }
        self.at += 1;
        while (self.at < self.s.len and self.s[self.at] & 0xc0 == 0x80) { self.at += 1; }
    }

    fn quoted(self: *Reader) ![]const u8 {
        const q = self.s[self.at];
        const from = self.at + 1;
        var i = from;
        while (i < self.s.len and self.s[i] != q) { i += if (self.s[i] == '\\') 2 else 1; }
        if (i >= self.s.len) return self.fail("the closing quote is missing");
        self.at = i + 1;
        const x = self.s[from..i];
        if (x.len > 200 and x.index_of_byte('\\') != null)
            return self.fail("text with '\\' in it can have 200 bytes at most");
        return x;
    }

    fn attribute(self: *Reader) !Part {
        self.at += 1;
        _ = self.skip();
        if (self.eat('*') and self.peek() != '|') return self.fail("an attribute's name goes here");
        _ = self.eat('|');
        var p = Part{ .op = .attr, .name = try self.name() };
        _ = self.skip();
        if (self.eat(']')) return p;
        const c = self.peek();
        if (c == '=') { p.how = '='; self.at += 1; }
        else if (c in .{ '~', '|', '^', '$', '*' } and self.at + 1 < self.s.len and self.s[self.at + 1] == '=') {
            p.how = c;
            self.at += 2;
        }
        else return self.fail(if (c == '!') "'!=' isn't CSS: write :not([name=value])"
            else "']' or one of = ~= |= ^= $= *= goes here");
        _ = self.skip();
        const q = self.peek();
        p.value = if (q in .{ '"', '\'' }) try self.quoted()
            else if (ascii.is_digit(q)) return self.fail("a value that starts with a digit needs quotes: [name='5']")
            else self.name() catch return self.fail("the value goes in quotes: [name='…']");
        _ = self.skip();
        p.fold = one_of(p.name, folded);
        if (self.peek() in .{ 'i', 'I', 's', 'S' }) {
            p.fold = self.peek() in .{ 'i', 'I' };
            self.at += 1;
            _ = self.skip();
        }
        if (!self.eat(']')) return self.fail("the ']' is missing");
        return p;
    }

    fn pseudo(self: *Reader) !void {
        self.at += 1;
        if (self.peek() == ':')
            return self.fail("'::name' is a part the browser draws, not an element: take the text with inner_text, an attribute with attr");
        const from = self.at;
        const x = try self.name();
        if (self.eat('(')) return self.call(x, from);
        for w in words { if (ascii.eql_ignore_case(x, w.name)) return self.push(w.part); }
        if (ascii.eql_ignore_case(x, "only-child")) {
            try self.push(nth(0, 1, 0));
            return self.push(nth(0, 1, from_end));
        }
        if (ascii.eql_ignore_case(x, "only-of-type")) {
            try self.push(nth(0, 1, same_type));
            return self.push(nth(0, 1, same_type | from_end));
        }
        self.at = from;
        if (one_of(
            x,
            "hover active focus focus-visible focus-within visited target playing paused fullscreen modal popover-open autofill"
        ))
            return self.fail("this one depends on what the person is doing in the browser: a page that was only read has none");
        if (one_of(x, "before after first-line first-letter"))
            return self.fail("this is a part the browser draws, not an element");
        if (one_of(x, "first last eq even odd gt lt visible hidden text button checkbox radio input header"))
            return self.fail("this one is jQuery's, not CSS: take .first(), an item of .to_slice(a), or :nth-child(…)");
        if (one_of(x, "is where not has contains nth-child nth-last-child nth-of-type nth-last-of-type lang"))
            return self.fail("it needs '(…)' after the name");
        return self.fail("no such pseudo-class here: there are :first-child :last-child :only-child :nth-child(…) (also -of-type, -last-), :not(…) :is(…) :has(…), :empty :root :scope, :contains('…'), :checked :disabled :enabled :link :lang(…)");
    }

    // 带括号的，已经过了 (
    fn call(self: *Reader, x: []const u8, from: usize) !void {
        const start = self.out.len;
        const group: ?Op = if (one_of(x, "is where matches any -webkit-any")) .is
            else if (one_of(x, "not")) .not
            else if (one_of(x, "has")) .has
            else null;
        if (group) |op| {
            try self.list(true, op == .has);
            return self.push(.{ .op, .from = start });
        }
        _ = self.skip();
        const end = one_of(x, "nth-last-child nth-last-of-type");
        const typed = one_of(x, "nth-of-type nth-last-of-type");
        if (end or typed or one_of(x, "nth-child")) {
            var p = try self.formula();
            p.how = (if (end) from_end else 0) | (if (typed) same_type else 0);
            _ = self.skip();
            if (!typed
                    and self.s[self.at..].starts_with("of")
                    and self.at + 2 < self.s.len
                    and is_space(self.s[self.at + 2])) {
                self.at += 2;
                try self.list(true, false);
                p.how |= of_list;
                p.from = start;
                return self.push(p);
            }
            if (!self.eat(')')) return self.fail("only 'odd', 'even', '3', '2n+1' go in here");
            return self.push(p);
        }
        const op: Op = if (one_of(x, "contains -soup-contains")) .contains else if (one_of(x, "lang")) .lang else {
            self.at = from;
            return self.fail("no such pseudo-class here: ':name(…)' is one of nth-child, nth-last-child, nth-of-type, nth-last-of-type, not, is, where, has, contains, lang");
        };
        const value = if (self.peek() in .{ '"', '\'' }) try self.quoted()
            else if (op == .lang) try self.name()
            else return self.fail("the text goes in quotes: :contains('…')");
        _ = self.skip();
        if (!self.eat(')')) return self.fail("a ')' is missing");
        return self.push(.{ .op, .value });
    }

    // odd、even、5、2n+1、-n+3
    fn formula(self: *Reader) !Part {
        if (self.word("odd")) return nth(2, 1, 0);
        if (self.word("even")) return nth(2, 0, 0);
        const minus = self.eat('-');
        if (!minus) _ = self.eat('+');
        const k = try self.number();
        if (self.peek() not in .{ 'n', 'N' }) {
            const b = k ?? return self.fail("'odd', 'even', a number or something like '2n+1' goes in here");
            return nth(0, if (minus) -b else b, 0);
        }
        self.at += 1;
        const a = (k ?? 1) * (if (minus) -1 else 1);
        const back = self.at;
        _ = self.skip();
        const sign = self.peek();
        if (sign not in .{ '+', '-' }) { self.at = back; return nth(a, 0, 0); }
        self.at += 1;
        _ = self.skip();
        const b = try self.number() ?? return self.fail("a number goes after the sign");
        return nth(a, if (sign == '-') -b else b, 0);
    }

    fn word(self: *Reader, w: []const u8) bool {
        const rest = self.s[self.at..];
        if (rest.len < w.len or !ascii.eql_ignore_case(rest[0..w.len], w)) return false;
        self.at += w.len;
        return true;
    }

    fn number(self: *Reader) !?i32 {
        if (!ascii.is_digit(self.peek())) return null;
        var n: i32 = 0;
        while (ascii.is_digit(self.peek())) : (self.at += 1) {
            if (n > 100_000_000) return self.fail("the number is too big");
            n = n * 10 + (self.peek() - '0') as i32;
        }
        return n;
    }
};

// 网页里这些属性的值不分大小写（HTML 标准第 4.16.2 节）：[type=checkbox] 认 type="CheckBox"
const folded =
    \\ accept accept-charset align alink axis bgcolor charset checked clear codetype color compact declare defer dir direction disabled
    \\ enctype face frame hreflang http-equiv lang language link media method multiple nohref noresize noshade nowrap readonly rel rev
    \\ rules scope scrolling selected shape target text type valign valuetype vlink
;

fn starts_name(c: u8) bool { return ascii.is_alpha(c) or c in .{ '_', '-', '\\' } or c >= 0x80; }

fn nth(a: i32, b: i32, how: u8) Part { return .{ .op = .nth, .a, .b, .how }; }

const Word = struct { name: []const u8, part: Part };

const words = [_]Word{
    .{ .name = "first-child", .part = .{ .op = .nth, .b = 1 } },
    .{ .name = "last-child", .part = .{ .op = .nth, .b = 1, .how = from_end } },
    .{ .name = "first-of-type", .part = .{ .op = .nth, .b = 1, .how = same_type } },
    .{ .name = "last-of-type", .part = .{ .op = .nth, .b = 1, .how = same_type | from_end } },
    .{ .name = "empty", .part = .{ .op = .empty } },
    .{ .name = "root", .part = .{ .op = .root } },
    .{ .name = "scope", .part = .{ .op = .scope } },
    .{ .name = "checked", .part = .{ .op = .checked } },
    .{ .name = "disabled", .part = .{ .op = .disabled } },
    .{ .name = "enabled", .part = .{ .op = .enabled } },
    .{ .name = "link", .part = .{ .op = .link } },
    .{ .name = "any-link", .part = .{ .op = .link } }
};

fn one_of(x: []const u8, names: []const u8) bool {
    var it = names.split_whitespace();
    while (it.next()) |w| { if (ascii.eql_ignore_case(x, w)) return true; }
    return false;
}

// ---------------------------------------------------------------- 对

// 没对上时，往外再找还有没有用：here 这个不行、别的祖先也许行；beside 哥哥们都不行；never 往上都不行
const Fit = enum { yes, here, beside, never };

const Look = struct {
    scope: *const Node,
    seen: [4]Seen = #splat([4]Seen, .{}),

    // 上回数到第几个：照文档的先后一个个问时，不用每次从头数
    const Seen = struct {
        part: u8 = 255,
        node: ?*const Node = null,
        index: i64 = 0,
        parent: ?*const Node = null,
        total: i64 = 0
    };

    fn fits(self: *Look, sel: *const Selector, n: *const Node) bool { return self.any(sel, 0, sel.len, n); }

    // [lo, hi) 里逗号隔开的几条，有一条对上
    fn any(self: *Look, sel: *const Selector, lo: u8, hi: u8, n: *const Node) bool {
        var end = hi;
        while (end > lo) {
            const from = sel.parts[end - 1].from;
            if (self.fit(sel, from, end - 1, n) == .yes) return true;
            end = from;
        }
        return false;
    }

    fn fit(self: *Look, sel: *const Selector, lo: u8, hi: u8, n: *const Node) Fit {
        var i = hi;
        while (i > lo) {
            i -= 1;
            const p = &sel.parts[i];
            if (p.op == .comb) return self.around(sel, lo, i, p.how, n);
            const inner = p.op in .{ .is, .not, .has } or (p.op == .nth and p.how & of_list != 0);
            if (!self.one(sel, i, n)) return .here;
            if (inner) i = p.from;
        }
        return .yes;
    }

    fn around(self: *Look, sel: *const Selector, lo: u8, i: u8, how: u8, n: *const Node) Fit {
        if (how in .{ '+', '~' }) {
            var x = before(n);
            while (x) |b| : (x = before(b)) {
                const r = self.fit(sel, lo, i, b);
                if (r != .here or how == '+') return r;
            }
            return .beside;
        }
        var x = n.parent;
        while (x) |up| : (x = up.parent) {
            const r = if (up.kind == .element or up == self.scope) self.fit(sel, lo, i, up) else Fit.here;
            if (how == '>' or r in .{ .yes, .never }) return r;
        }
        return .never;
    }

    fn one(self: *Look, sel: *const Selector, i: u8, n: *const Node) bool {
        const p = &sel.parts[i];
        if (n.kind != .element and p.op != .scope) return false; // 整篇文档：只有 :scope 能是它
        var buf: [256]u8 = undefined;
        return switch (p.op) {
            .any => true,
            .tag => ascii.eql_ignore_case(plain(p.name, &buf), n.name),
            .id => if (n.attr("id")) |x| x == plain(p.value, &buf) else false,
            .class => if (n.attr("class")) |x| has_word(x, plain(p.value, &buf), false) else false,
            .attr => has_attr(p, n),
            .scope => n == self.scope or (self.scope.kind == .document and is_root(n)),
            .root => is_root(n),
            .empty => {
                var x = n.first;
                while (x) |k| : (x = k.next) {
                    if (k.kind == .element or (k.kind == .text and k.data.len != 0)) return false;
                }
                return true;
            },
            .nth => self.at_nth(sel, i, n),
            .is => self.any(sel, p.from, i, n),
            .not => !self.any(sel, p.from, i, n),
            .has => self.has_inside(sel, p.from, i, n),
            .contains => contains_text(n, plain(p.value, &buf)),
            .checked => if (n.tag == .option) is_chosen(n)
                else n.tag == .input and n.attr("checked") != null and one_of(n.attr("type") ?? "", "checkbox radio"),
            .disabled => is_control(n) and is_disabled(n),
            .enabled => is_control(n) and !is_disabled(n),
            .link => n.tag in .{ .a, .area } and n.attr("href") != null,
            .lang => speaks(n, plain(p.value, &buf)),
            .comb, .alt => false
        };
    }

    fn at_nth(self: *Look, sel: *const Selector, i: u8, n: *const Node) bool {
        const p = &sel.parts[i];
        if (p.how & of_list != 0 and !self.any(sel, p.from, i, n)) return false;
        const back = p.how & from_end != 0;
        if (p.a == 0) { // 第几个是定的：数过了就停
            var k: i64 = 1;
            var x = if (back) n.next else n.prev;
            while (x) |s| : (x = if (back) s.next else s.prev) {
                if (!self.counts(sel, i, s, n)) continue;
                k += 1;
                if (k > p.b) return false;
            }
            return k == p.b;
        }
        const seen = &self.seen[i % self.seen.len];
        const known = seen.part == i
            and (p.how & same_type == 0 or if (seen.node) |s| s.name == n.name and s.space == n.space else false);
        var k: i64 = 1;
        var x = n.prev;
        while (x) |s| : (x = s.prev) {
            if (known and seen.node == s) { k += seen.index; break; }
            if (self.counts(sel, i, s, n)) k += 1;
        }
        if (back and !(known and seen.parent == n.parent)) {
            var total = k;
            var y = n.next;
            while (y) |s| : (y = s.next) { if (self.counts(sel, i, s, n)) total += 1; }
            seen.total = total;
        }
        seen.part = i;
        seen.node = n;
        seen.index = k;
        seen.parent = n.parent;
        const d = (if (back) seen.total - k + 1 else k) - p.b;
        return d % p.a == 0 and d / p.a >= 0;
    }

    fn counts(self: *Look, sel: *const Selector, i: u8, s: *const Node, n: *const Node) bool {
        const p = &sel.parts[i];
        return s.kind == .element and (p.how & same_type == 0 or (s.name == n.name and s.space == n.space))
            and (p.how & of_list == 0 or self.any(sel, p.from, i, s));
    }

    // :has(…)：里面的（+、~ 开头的：后面的弟弟和它们里面的）有一个对上
    fn has_inside(self: *Look, sel: *const Selector, lo: u8, hi: u8, n: *const Node) bool {
        var end = hi;
        while (end > lo) {
            const from = sel.parts[end - 1].from;
            const beside = sel.parts[from + 1].how in .{ '+', '~' };
            var look = Look{ .scope = n };
            const inside = if (beside) n.parent ?? n else n;
            var x = if (beside) n.next else n.first;
            while (x) |k| : (x = k.after(inside)) {
                if (k.kind == .element and look.fit(sel, from, end - 1, k) == .yes) return true;
            }
            end = from;
        }
        return false;
    }
};

fn before(n: *const Node) ?*const Node {
    var x = n.prev;
    while (x) |p| : (x = p.prev) { if (p.kind == .element) return p; }
    return null;
}

fn is_root(n: *const Node) bool { return if (n.parent) |p| p.kind == .document else true; }

fn has_attr(p: *const Part, n: *const Node) bool {
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const x = n.attr(plain(p.name, &b1)) ?? return false;
    const v = plain(p.value, &b2);
    return switch (p.how) {
        0 => true,
        '=' => same(x, v, p.fold),
        '~' => has_word(x, v, p.fold),
        '|' => same(x, v, p.fold) or (x.len > v.len and x[v.len] == '-' and same(x[0..v.len], v, p.fold)),
        '^' => v.len != 0 and x.len >= v.len and same(x[0..v.len], v, p.fold),
        '$' => v.len != 0 and x.len >= v.len and same(x[x.len - v.len ..], v, p.fold),
        else => v.len != 0 and (if (p.fold) x.contains_ignore_case(v) else x.contains(v))
    };
}

fn same(a: []const u8, b: []const u8, fold: bool) bool { return if (fold) ascii.eql_ignore_case(a, b) else a == b; }

fn has_word(s: []const u8, w: []const u8, fold: bool) bool {
    if (w.len == 0) return false;
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and is_space(s[i])) { i += 1; }
        const from = i;
        while (i < s.len and !is_space(s[i])) { i += 1; }
        if (same(s[from..i], w, fold)) return true;
    }
    return false;
}

// 下拉框里选着的：最后一个写了 selected 的，都没写就是头一个能选的
fn is_chosen(n: *const Node) bool {
    var box = n.parent;
    while (box) |b| : (box = b.parent) { if (b.tag == .select) break; }
    const select = box ?? return n.attr("selected") != null;
    const size = (select.attr("size") ?? "").trim().trim_start("+");
    const rows = fmt.parse_int(u32, size[0 .. size.index_where(|c| => !ascii.is_digit(c)) ?? size.len]) catch 1;
    if (select.attr("multiple") != null or rows > 1) return n.attr("selected") != null;
    var chosen: ?*const Node = null;
    var usable: ?*const Node = null;
    var x = select.first;
    while (x) |k| : (x = k.after(select)) {
        if (k.tag != .option) continue;
        if (k.attr("selected") != null) chosen = k;
        if (usable == null and !is_disabled(k)) usable = k;
    }
    return (chosen ?? usable) == n;
}

fn is_control(n: *const Node) bool {
    return n.tag in .{ .button, .input, .select, .textarea, .optgroup, .option, .fieldset };
}

fn is_disabled(n: *const Node) bool {
    if (n.attr("disabled") != null) return true;
    var inner = n;
    var x = n.parent;
    while (x) |p| : (x = p.parent) {
        if (n.tag == .option and p.tag == .optgroup and p.attr("disabled") != null) return true;
        if (n.tag not in .{ .option, .optgroup } and p.tag == .fieldset and p.attr("disabled") != null) {
            if (!(inner.name == "legend" and before(inner) == null)) return true; // 头一个 <legend> 里的不受管
        }
        inner = p;
    }
    return false;
}

// 说的是哪种话：最近的祖先写的 lang
fn speaks(n: *const Node, want: []const u8) bool {
    var x: ?*const Node = n;
    while (x) |k| : (x = k.parent) {
        const lang = k.attr("lang") ?? continue;
        return want.len != 0
            and lang.len >= want.len
            and ascii.eql_ignore_case(lang[0..want.len], want)
            and (lang.len == want.len or lang[want.len] == '-');
    }
    return false;
}

// 里面的字接起来有没有 w（可以跨着 <b> 这样的标签）
fn contains_text(n: *const Node, w: []const u8) bool {
    if (w.len == 0) return true;
    var x = n.first;
    while (x) |t| : (x = t.after(n)) {
        if (t.kind != .text) continue;
        if (t.data.contains(w)) return true;
        for i in [t.data.len -| (w.len - 1) .. t.data.len) { if (goes_on(t, i, w, n)) return true; }
    }
    return false;
}

fn goes_on(from: *const Node, at: usize, w: []const u8, inside: *const Node) bool {
    var left = w;
    var x: ?*const Node = from;
    var skip = at;
    while (x) |t| : (x = t.after(inside)) {
        if (t.kind != .text) continue;
        const s = t.data[skip..];
        skip = 0;
        const n = #min(s.len, left.len);
        if (s[0..n] != left[0..n]) return false;
        left = left[n..];
        if (left.len == 0) return true;
    }
    return false;
}

// 解开反斜杠：\31 23 → 123，sm\:flex → sm:flex
fn plain(s: []const u8, buf: *[256]u8) []const u8 {
    var i = s.index_of_byte('\\') ?? return s;
    var n = i;
    mem.copy(buf[0..n], s[0..n]);
    while (i < s.len) {
        if (s[i] != '\\' or i + 1 >= s.len) { buf[n] = s[i]; n += 1; i += 1; continue; }
        i += 1;
        if (s[i] == '\n') { i += 1; continue; } // 字里折行
        var cp: u32 = 0;
        const from = i;
        while (i < s.len and i < from + 6 and ascii.is_hex(s[i])) : (i += 1) {
            cp = cp * 16 + (if (ascii.is_digit(s[i])) s[i] - '0' else (s[i] | 0x20) - 'a' + 10);
        }
        if (i == from) { buf[n] = s[i]; n += 1; i += 1; continue; }
        if (i < s.len and is_space(s[i])) i += 1;
        if (cp == 0 or cp > 0x10ffff or cp in [0xd800..0xdfff]) cp = 0xfffd;
        var one: [4]u8 = undefined;
        const len = text.encode(cp, &one);
        mem.copy(buf[n .. n + len], one[0..len]);
        n += len;
    }
    return buf[0..n];
}
