//*
第二遍：一段字里的强调、代码、链接、图。先从左往右走一趟：* _ ~ 先当字放着、记在一个栈上，[ 也是；遇到 ] 回头看成不成链接，
最后（和每个链接里）把栈上的配对（规范附录里的算法）。配不上的就是字。
*//
import std.core.text.html;
import .index.{Link, Node, Options, What};
import .tag;
import std.core.collections.{HashMap, List};
import std.core.fmt;
import std.core.mem;
import std.core.text;
import std.core.text.ascii;

/// [名字]: 网址 "标题"。名字不分大小写、空白算一个空格；同一个名字先写的算
pub const Refs = struct {
    @arena a: mem.Allocator,
    of: HashMap([]const u8, Link) = .{},

    pub fn init(a: mem.Allocator) Refs { return .{ .a }; }

    // label 带着方括号
    fn key(self: *const Refs, label: []const u8) []const u8 {
        var out = List(u8).init(self.a);
        for w in label[1 .. label.len - 1].split_any(" \t\r\n") {
            if (w.len == 0) continue;
            if (out.items.len != 0) out.push(' ');
            out.append_slice(w);
        }
        return text.fold(self.a, out.items) catch out.items;
    }
};

// 一串 * _ ~：先当字放在 node 里
const Run = struct {
    c: u8,
    n: usize,
    first_n: usize, // 原来有几个（三的倍数那条规矩看它）
    node: *Node,
    prev: ?*Run,
    next: ?*Run = null,
    opens: bool,
    closes: bool,
};

const Bracket = struct {
    node: *Node,
    prev: ?*Bracket,
    run: ?*Run, // 它前面的那一串：里面的配对配到这里为止
    at: usize, // [ 在哪
    image: bool,
    active: bool = true, // 链接里不能再有链接
    nested: bool = false, // 后面还有 [
};

pub const Inlines = struct {
    @arena a: mem.Allocator,
    o: Options,
    refs: *Refs,
    s: []const u8 = "",
    at: usize = 0,
    into: *Node = undefined,
    runs: ?*Run = null,
    brackets: ?*Bracket = null,
    notes: []const *Node = &.{}, // 写了的脚注
    used: List(*Node), // 用到的，照先后

    pub fn init(a: mem.Allocator, o: Options, refs: *Refs) Inlines {
        return .{ .a, .o, .refs, .used = .init(a) };
    }

    pub fn read(self: *Inlines, into: *Node, s: []const u8) void {
        self.s = s.trim();
        self.at = 0;
        self.into = into;
        self.runs = null;
        self.brackets = null;
        while (self.at < self.s.len) { self.one(); }
        self.pair(null);
        self.tidy(into, false);
    }

    fn make(self: *Inlines, what: What) *Node {
        const n = mem.create(self.a, Node);
        n.* = .{ .what, .line = self.into.line, .last_line = self.into.last_line };
        return n;
    }

    fn add(self: *Inlines, what: What) void { self.into.append(self.make(what)); }

    fn peek(self: *const Inlines) u8 {
        return if (self.at < self.s.len) self.s[self.at] else 0;
    }

    fn rest(self: *const Inlines) []const u8 { return self.s[self.at..]; }

    // ------------------------------------------------------------ 一样一样来

    fn one(self: *Inlines) void {
        const c = self.s[self.at];
        switch (c) {
            '\n' => return self.newline(),
            '\\' => return self.escape(),
            '`' => return self.code(),
            '*', '_' => return self.run(c),
            '~' => if (self.o.github) return self.run(c),
            '[' => {
                if (self.note()) return;
                return self.bracket(false);
            },
            '!' => if (self.rest().starts_with("![")) {
                if (self.note_at(self.at + 1) == null) return self.bracket(true);
            },
            ']' => return self.close_bracket(),
            '<' => {
                if (self.autolink()) return;
                if (tag.scan(self.rest())) |n| {
                    self.add(.{ .html_span = self.rest()[0..n] });
                    self.at += n;
                    return;
                }
            },
            '&' => if (html.entity_at(self.rest())) |f| {
                self.add(.{ .text = mem.dupe(self.a, u8, f.text[0..f.size]) });
                self.at += f.len;
                return;
            },
            else => if (self.bare_link(self.at)) |n| {
                const shown = self.rest()[0..n];
                self.link_to(if (shown.starts_with("www.")) join(self.a, "http://", shown) else shown, shown);
                self.at += n;
                return;
            },
        }
        const from = self.at;
        self.at += 1;
        while (self.at < self.s.len and !is_special(self.s[self.at]) and self.bare_link(self.at) == null) self.at += 1;
        self.add(.{ .text = self.s[from..self.at] });
    }

    fn newline(self: *Inlines) void {
        self.at += 1;
        var hard = false;
        if (self.into.last) |n| if (n.what is .text t) {
            const bare = t.trim_end(" ");
            hard = t.len - bare.len >= 2;
            n.what = .{ .text = bare };
        };
        self.add(if (hard) .hard_break else .soft_break);
        while (self.peek() == ' ') self.at += 1;
    }

    fn escape(self: *Inlines) void {
        self.at += 1;
        const c = self.peek();
        if (c == '\n') {
            self.at += 1;
            self.add(.hard_break);
        } else if (c != 0 and is_mark(c)) {
            self.add(.{ .text = self.rest()[0..1] });
            self.at += 1;
        } else self.add(.{ .text = "\\" });
    }

    // `代码`：两头一样多的反引号；换行当空格，两头各有一个空格的去掉
    fn code(self: *Inlines) void {
        const n = same(self.rest());
        const from = self.at + n;
        var i = from;
        while (self.s[i..].index_of("`")) |k| {
            i += k;
            const m = same(self.s[i..]);
            if (m != n) {
                i += m;
                continue;
            }
            var t = self.s[from..i].replace(self.a, "\n", " ") as []const u8;
            if (t.len > 1 and t[0] == ' ' and t[^1] == ' ' and t.trim(" ").len != 0) t = t[1 .. t.len - 1];
            self.add(.{ .code_span = t });
            self.at = i + m;
            return;
        }
        self.add(.{ .text = self.rest()[0..n] });
        self.at = from;
    }

    // <https://…>、<a@b.c>
    fn autolink(self: *Inlines) bool {
        const s = self.rest();
        const end = s.index_of(">") ?? return false;
        const body = s[1..end];
        if (body.index_of_any(" <") != null or body.any(|c| => c < 0x20)) return false;
        const scheme = body.index_of(":") ?? 0;
        const url = scheme >= 2 and scheme <= 32 and ascii.is_alpha(body[0])
            and body[0..scheme].all(|c| => ascii.is_alnum(c) or c in .{ '+', '.', '-' });
        if (!url and !is_email(body)) return false;
        self.link_to(if (url) body else join(self.a, "mailto:", body), body);
        self.at += end + 1;
        return true;
    }

    fn link_to(self: *Inlines, url: []const u8, shown: []const u8) void {
        const n = self.make(.{ .link = .{ .url, .title = "" } });
        n.append(self.make(.{ .text = shown }));
        self.into.append(n);
    }

    // ------------------------------------------------------------ 强调

    fn run(self: *Inlines, c: u8) void {
        const n = same(self.rest());
        const before = if (self.at == 0) '\n' as u32 else last_char(self.s[0..self.at]);
        const after = if (self.at + n == self.s.len) '\n' as u32 else text.decode(self.s[self.at + n ..]).cp;
        const node = self.make(.{ .text = self.rest()[0..n] });
        self.into.append(node);
        self.at += n;
        if (c == '~' and n > 2) return;
        const edge = is_white(before) or is_punct(before); // 前面、后面不挨着字
        const edge_after = is_white(after) or is_punct(after);
        const left = !is_white(after) and (!is_punct(after) or edge);
        const right = !is_white(before) and (!is_punct(before) or edge_after);
        const under = c == '_'; // 词中间的下划线不算：snake_case
        const opens = left and (!under or !right or is_punct(before));
        const closes = right and (!under or !left or is_punct(after));
        if (!opens and !closes) return;
        const r = mem.create(self.a, Run);
        r.* = .{ .c, .n, .first_n = n, .node, .prev = self.runs, .opens, .closes };
        if (self.runs) |p| p.next = r;
        self.runs = r;
    }

    fn take_out(self: *Inlines, r: *Run) void {
        if (r.prev) |p| p.next = r.next;
        if (r.next) |x| x.prev = r.prev else self.runs = r.prev;
    }

    // 把 bottom 以后的配好对，剩下的当字
    fn pair(self: *Inlines, bottom: ?*Run) void {
        var floors: [18]?*Run = #splat([18]?*Run, bottom); // 每一种的开头，往前找到这里为止：找过没有的不再找
        var r = self.runs;
        while (r) |x| {
            if (x.prev == bottom) break;
            r = x.prev;
        }
        while (r) |x| {
            if (!x.closes) {
                r = x.next;
                continue;
            }
            const kind: usize = if (x.c == '~') 15 + x.first_n
                else (if (x.c == '_') 0 else 6 as usize) + (if (x.opens) 3 else 0 as usize) + x.first_n % 3;
            var from = x.prev;
            while (from != null and from != bottom and from != floors[kind]) {
                const f = from;
                // 两头都能开能关的，加起来是三的倍数时不配（除非各自都是）
                const odd = (x.opens or f.closes) and x.first_n % 3 != 0 and (f.first_n + x.first_n) % 3 == 0;
                if (f.c == x.c and f.opens and (if (x.c == '~') f.n == x.n else !odd)) break;
                from = f.prev;
            }
            if (from == null or from == bottom or from == floors[kind]) {
                const next = x.next;
                floors[kind] = x.prev;
                if (!x.opens) self.take_out(x);
                r = next;
                continue;
            }
            const f = from;
            const used: usize = if (x.c == '~') x.n else if (x.n >= 2 and f.n >= 2) 2 else 1;
            const e = self.make(if (x.c == '~') .strike else if (used == 1) .emph else .strong);
            while (f.node.next) |n| {
                if (n == x.node) break;
                e.append(n);
            }
            f.node.insert_after(e);
            f.next = x; // 中间没配上的不用再看
            x.prev = f;
            for one in .{ f, x } {
                one.n -= used;
                one.node.what = .{ .text = one.node.what.text[used..] };
                if (one.n == 0) {
                    one.node.unlink();
                    self.take_out(one);
                }
            }
            if (x.n == 0) r = x.next;
        }
        self.runs = bottom;
        if (bottom) |b| b.next = null;
    }

    // i 处的 [^名字]：写了这条脚注才算
    fn note_at(self: *const Inlines, i: usize) ?*Node {
        const s = self.s[i..];
        if (self.notes.len == 0 or !s.starts_with("[^")) return null;
        const end = s.index_of("]") ?? return null;
        for n in self.notes { if (n.what.note.name.eql_ignore_case(s[2..end])) return n; }
        return null;
    }

    fn note(self: *Inlines) bool {
        const n = self.note_at(self.at) ?? return false;
        const x = &n.what.note;
        if (x.number == 0) {
            self.used.push(n);
            x.number = self.used.items.len as u32;
        }
        x.use += 1;
        self.add(.{ .note_ref = x.* });
        self.at += x.name.len + 3;
        return true;
    }

    // ------------------------------------------------------------ 链接、图

    fn bracket(self: *Inlines, image: bool) void {
        const n = if (image) 2 else 1 as usize;
        const node = self.make(.{ .text = self.rest()[0..n] });
        self.into.append(node);
        if (self.brackets) |b| b.nested = true;
        const b = mem.create(self.a, Bracket);
        b.* = .{ .node, .prev = self.brackets, .run = self.runs, .at = self.at + n - 1, .image };
        self.brackets = b;
        self.at += n;
    }

    fn close_bracket(self: *Inlines) void {
        self.at += 1;
        const after = self.at;
        const b = self.brackets ?? {
            self.add(.{ .text = "]" });
            return;
        };
        self.brackets = b.prev;
        const link = if (!b.active) null else self.target() ?? self.by_name(b, after);
        if (link == null) {
            self.at = after;
            self.add(.{ .text = "]" });
            return;
        }
        const n = self.make(if (b.image) .{ .image = link } else .{ .link = link });
        while (b.node.next) |x| { n.append(x); }
        self.into.append(n);
        self.pair(b.run);
        b.node.unlink();
        if (b.image) return;
        var x = self.brackets;
        while (x) |y| : (x = y.prev) { if (!y.image) y.active = false; }
    }

    // (网址 "标题")；不是的话站在原地
    fn target(self: *Inlines) ?Link {
        const from = self.at;
        if (self.peek() != '(') return null;
        self.at += 1;
        self.gap();
        if (self.destination()) |url| {
            const had = self.at;
            self.gap();
            const title = if (self.at != had) self.title() else null;
            self.gap();
            if (self.peek() == ')') {
                self.at += 1;
                return Link{ .url, .title = title ?? "" };
            }
        }
        self.at = from;
        return null;
    }

    // [名字][别处写的]、[名字][]、[名字]
    fn by_name(self: *Inlines, b: *const Bracket, after: usize) ?Link {
        const n = self.label();
        const name = if (n > 2) self.s[after .. after + n] else if (!b.nested) self.s[b.at..after] else return null;
        if (n == 0) self.at = after;
        return self.refs.of.get(self.refs.key(name));
    }

    // 空白，最多跨一行
    fn gap(self: *Inlines) void {
        var lines: u32 = 0;
        while (self.peek() in .{ ' ', '\t', '\n' }) : (self.at += 1) {
            if (self.peek() == '\n') {
                lines += 1;
                if (lines > 1) return;
            }
        }
    }

    // [里面不能再有没写 \ 的方括号]：有多长；不是是 0
    fn label(self: *Inlines) usize {
        const s = self.rest();
        if (s.len == 0 or s[0] != '[') return 0;
        var i: usize = 1;
        while (i < s.len and i <= 1000) : (i += 1) {
            if (s[i] == '\\') i += 1 else if (s[i] == '[') return 0 else if (s[i] == ']') {
                self.at += i + 1;
                return i + 1;
            }
        }
        return 0;
    }

    fn destination(self: *Inlines) ?[]const u8 {
        const s = self.rest();
        var i: usize = 0;
        if (s.starts_with("<")) {
            i = 1;
            while (i < s.len and s[i] != '>') : (i += 1) {
                if (s[i] in .{ '\n', '<' }) return null;
                if (s[i] == '\\') i += 1;
            }
            if (i >= s.len) return null;
            self.at += i + 1;
            return unescape(self.a, s[1..i]);
        }
        var deep: u32 = 0; // 括号要成对；最多套 32 层（同 cmark）：不然一串 [a]( 每个都要扫到底
        while (i < s.len and s[i] > ' ' and s[i] != 0x7f) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len and is_mark(s[i + 1])) i += 1
            else if (s[i] == '(') {
                deep += 1;
                if (deep > 32) return null;
            } else if (s[i] == ')') {
                if (deep == 0) break;
                deep -= 1;
            }
        }
        if (deep != 0 or (i == 0 and (s.len == 0 or s[0] != ')'))) return null;
        self.at += i;
        return unescape(self.a, s[0..i]);
    }

    fn title(self: *Inlines) ?[]const u8 {
        const s = self.rest();
        if (s.len == 0 or s[0] not in .{ '"', '\'', '(' }) return null;
        const end = if (s[0] == '(') ')' else s[0];
        var i: usize = 1;
        while (i < s.len) : (i += 1) {
            if (s[i] == end) {
                self.at += i + 1;
                return unescape(self.a, s[1..i]);
            }
            if (s[i] == '\\') i += 1 else if (s[0] == '(' and s[i] == '(') return null;
        }
        return null;
    }

    /// s 开头是不是一条 [名字]: 网址 "标题"：是的话给它有多长；keep 时记下
    pub fn reference(self: *Inlines, s: []const u8, keep: bool) ?usize {
        self.s = s;
        self.at = 0;
        const n = self.label();
        if (n == 0 or self.peek() != ':') return null;
        self.at += 1;
        self.gap();
        const url = self.destination() ?? return null;
        const before = self.at;
        self.gap();
        var title = if (self.at != before) self.title() else null;
        if (title == null) self.at = before;
        if (!self.line_end()) {
            if (title == null) return null;
            title = null; // 后面还有字：那不是标题。网址自己占一行的照样算
            self.at = before;
            if (!self.line_end()) return null;
        }
        const name = self.refs.key(s[0..n]);
        if (name.len == 0) return null;
        if (keep and !self.refs.of.contains(name)) self.refs.of.put(self.a, name, .{ .url, .title = title ?? "" });
        return self.at;
    }

    fn line_end(self: *Inlines) bool {
        while (self.peek() in .{ ' ', '\t' }) self.at += 1;
        if (self.at < self.s.len and self.s[self.at] != '\n') return false;
        self.at = #min(self.at + 1, self.s.len);
        return true;
    }

    // ------------------------------------------------------------ GitHub 的裸网址

    // i 处起是不是 www.、http://、https://、ftp://：是的话有多长
    fn bare_link(self: *const Inlines, i: usize) ?usize {
        const s = self.s[i..];
        if (s[0] not in .{ 'w', 'h', 'f' } or !self.o.github) return null;
        if (i > 0 and self.s[i - 1] not in .{ ' ', '\t', '\n', '*', '_', '~', '(' }) return null;
        const www = s.starts_with("www.");
        const head: usize = if (www) 0 else if (s.starts_with("http://")) 7 else if (s.starts_with("https://")) 8
            else if (s.starts_with("ftp://")) 6 else return null;
        var end = head;
        while (end < s.len and is_host(s[end])) end += 1;
        const host = s[head..end].trim_end(".");
        const cut = host.last_index_of(".");
        if (host.len == 0 or (www and host.count(".") == 0)) return null;
        const tail = if (cut) |k| host[(if (host[0..k].last_index_of(".")) |j| j + 1 else 0)..] else host;
        if (tail.contains("_")) return null; // 最后两段里不能有下划线
        while (end < s.len and s[end] > ' ' and s[end] != '<') end += 1;
        while (end > head) { // 末尾的标点是句子的；右括号比左括号多出来的也是
            const c = s[end - 1];
            const extra = c == ')' and s[0..end].count(")") > s[0..end].count("(");
            if (c == ';') {
                const at = s[0..end].last_index_of("&") ?? break; // …&copy; 是一个实体
                if (at + 1 == end - 1 or !s[at + 1 .. end - 1].all(ascii.is_alnum)) break;
                end = at;
            } else if (extra or c in .{ '?', '!', '.', ',', ':', '*', '_', '~', '\'', '"' }) end -= 1 else break;
        }
        return if (end > head) end else null;
    }

    // 挨着的字并成一段，里面的邮箱变成链接；链接里的不找
    fn tidy(self: *Inlines, of: *Node, linked: bool) void {
        var n = of.first;
        while (n) |x| : (n = x.next) {
            if (x.what is .text t) {
                var all = List(u8).init(self.a);
                while (x.next) |y| {
                    const more = if (y.what is .text m) m else break;
                    if (all.items.len == 0) all.append_slice(t);
                    all.append_slice(more);
                    y.unlink();
                }
                if (all.items.len != 0) x.what = .{ .text = all.items };
                if (x.what.text.len == 0) {
                    n = x.prev ?? x;
                    if (x.next != null or x.prev != null) x.unlink();
                    if (n == x) return self.tidy(of, linked);
                    continue;
                }
                if (self.o.github and !linked) self.email(x);
            } else self.tidy(x, linked or x.what is .link);
        }
    }

    // 字里的 a.b@c.d：拆成 前面的字、链接、后面的字
    fn email(self: *Inlines, n: *Node) void {
        const t = n.what.text;
        var from: usize = 0;
        while (t[from..].index_of("@")) |k| {
            const at = from + k;
            var lo = at;
            while (lo > 0 and (ascii.is_alnum(t[lo - 1]) or t[lo - 1] in .{ '.', '+', '-', '_' })) lo -= 1;
            var hi = at + 1;
            while (hi < t.len and is_host(t[hi])) hi += 1;
            const host = t[at + 1 .. hi].trim_end(".");
            hi = at + 1 + host.len;
            from = at + 1;
            if (lo == at or !host.contains(".") or !ascii.is_alnum(host[^1])) continue;
            const url = join(self.a, "mailto:", t[lo..hi]);
            if (t[0..lo].ends_with("mailto:") and (lo == 7 or !ascii.is_alnum(t[lo - 8]))) lo -= 7;
            const link = self.make(.{ .link = .{ .url, .title = "" } });
            link.append(self.make(.{ .text = t[lo..hi] }));
            n.insert_after(link);
            if (hi < t.len) link.insert_after(self.make(.{ .text = t[hi..] })); // 后面的接着由 tidy 找
            n.what = .{ .text = t[0..lo] };
            return;
        }
    }
};

fn join(a: mem.Allocator, x: []const u8, y: []const u8) []const u8 {
    return fmt.alloc_print(a, $"{x}{y}");
}

// 开头一样的有几个
fn same(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and s[n] == s[0]) n += 1;
    return n;
}

fn is_host(c: u8) bool { return ascii.is_alnum(c) or c in .{ '.', '-', '_' }; }

fn is_special(c: u8) bool {
    return c in .{ '\n', '\\', '`', '*', '_', '~', '[', ']', '!', '<', '&' };
}

// 能写 \ 的：ASCII 的标点
fn is_mark(c: u8) bool { return c > ' ' and c < 0x7f and !ascii.is_alnum(c); }

fn is_punct(cp: u32) bool {
    if (cp < 0x80) return is_mark(cp as u8);
    return text.category(cp) in .{ .pc, .pd, .ps, .pe, .pi, .pf, .po, .sm, .sc, .sk, .so };
}

fn is_white(cp: u32) bool { return cp in .{ ' ', '\t', '\n', 0xc, '\r' } or (cp >= 0x80 and text.category(cp) == .zs); }

fn last_char(s: []const u8) u32 {
    var i = s.len - 1;
    while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    return text.decode(s[i..]).cp;
}

// <a@b.c> 里的：域名每段字母、数字开头结尾，最长 63
fn is_email(s: []const u8) bool {
    const at = s.index_of("@") ?? return false;
    if (at == 0 or !s[0..at].all(|c| => ascii.is_alnum(c) or c in ".!#$%&'*+/=?^_`{|}~-")) return false;
    for part in s[at + 1 ..].split(".") {
        if (part.len == 0 or part.len > 63 or !ascii.is_alnum(part[0]) or !ascii.is_alnum(part[^1])) return false;
        if (!part.all(|c| => ascii.is_alnum(c) or c == '-')) return false;
    }
    return true;
}

/// \* 换成 *、&amp; 换成 &（网址、标题、``` 后面写的）；没有要换的给原来的
pub fn unescape(@arena a: mem.Allocator, s: []const u8) []const u8 {
    if (s.index_of_any("\\&") == null) return s;
    var out = List(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len and is_mark(s[i + 1])) i += 1
        else if (s[i] == '&') if (html.entity_at(s[i..])) |f| {
            out.append_slice(f.text[0..f.size]);
            i += f.len - 1;
            continue;
        };
        out.push(s[i]);
    }
    return out.items;
}
