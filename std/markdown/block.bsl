//*
第一遍：一行一行搭块。每来一行，先从外往里看开着的块接不接得上（引用要有 >，列表项要缩进够……）；再看这一行有没有开新的块；
剩下的字归最里面那个。段落里的字先攒着，全搭完才进第二遍（inline.bsl）：[名字]: 网址 可以写在用它的后面。
*//
import .index.{Align, List as ListOf, Node, Options, What};
import .inline.{Inlines, Refs, unescape};
import .tag;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;

// 一个还开着的块。节点上只放给人用的，搭的时候才要的在这里
const Open = struct {
    node: *Node,
    text: List(u8), // 段落、标题、代码、HTML 攒的字
    fence: u8 = 0, // 代码的围栏：` 或者 ~；0 是靠缩进的
    fence_len: usize = 0,
    fence_in: usize = 0, // 围栏自己缩进了几格：里面每行去掉这么多
    html: u8 = 0, // HTML 的第几种开头（1～7）：各有各的到哪里为止
    inner: usize = 0 // 列表项：里面的要缩进这么多
};

const Marker = struct { list: ListOf, inner: usize };
const Fits = enum { yes, no, done };
const Starts = enum { none, inside, leaf };

pub const Blocks = struct {
    @arena a: mem.Allocator,
    o: Options,
    stack: List(Open), // 开着的，从外到里
    kept: usize = 0, // 这一行接得上的有几层；开了新的就是全部
    line: []const u8 = "",
    number: u32 = 0,
    at: usize = 0, // 这一行看到哪了
    column: usize = 0,
    split_tab: bool = false, // 一个制表符只用掉一半
    next: usize = 0, // 下一个不是空白的
    next_column: usize = 0,
    indent: usize = 0,
    blank: bool = false,
    pending: List(Pending), // 等第二遍的，照先后
    notes: List(*Node), // 脚注的正文

    const Pending = struct { node: *Node, text: []const u8 };

    pub fn init(a: mem.Allocator, o: Options) Blocks {
        return .{ .a, .o, .stack = .init(a), .pending = .init(a), .notes = .init(a) };
    }

    pub fn read(self: *Blocks, text: []const u8) *Node {
        const root = self.node(.document);
        root.line = 1;
        self.stack.push(.{ .node = root, .text = .init(self.a) });
        var rest = text.strip_prefix("\u{feff}") ?? text;
        while (rest.len > 0) {
            const end = rest.index_of_any("\r\n") ?? rest.len;
            const line = rest[0..end];
            self.take(if (line.index_of_byte(0) == null) line else line.replace(self.a, "\0", "\u{fffd}"));
            rest = rest[#min(end + (if (rest[end..].starts_with("\r\n")) 2 else 1) as usize, rest.len)..];
        }
        while (self.stack.items.len > 0) { self.close(self.number); }
        var refs = Refs.init(self.a);
        var in = Inlines.init(self.a, self.o, &refs);
        for *p in self.pending.items { // [名字]: 网址 只能写在段落开头；全是它的段落就没了
            if (p.node.what != .paragraph) continue;
            while (in.reference(p.text, true)) |n| p.text = p.text[n..];
            if (p.text.trim().len == 0) p.node.unlink();
        }
        in.notes = self.notes.items;
        for p in self.pending.items {
            if (p.node.parent) |of| in.read(p.node, if (self.o.github) task(of, p.node, p.text) else p.text);
        }
        for n in self.notes.items { n.unlink(); }
        for n in in.used.items { root.append(n); }
        return root;
    }

    fn node(self: *Blocks, what: What) *Node {
        const n = mem.create(self.a, Node);
        n.* = .{ .what, .line = self.number, .last_line = self.number };
        return n;
    }

    fn tip(self: *Blocks) *Open { return &self.stack.items[^1]; }

    fn container(self: *Blocks) *Open { return &self.stack.items[self.kept - 1]; }

    // ------------------------------------------------------------ 在一行里走

    fn look(self: *Blocks) void {
        var i = self.at;
        var c = self.column;
        while (i < self.line.len) : (i += 1) {
            if (self.line[i] == ' ') { c += 1; } else if (self.line[i] == '\t') { c += 4 - c % 4; } else break;
        }
        self.blank = i == self.line.len;
        self.next = i;
        self.next_column = c;
        self.indent = c - self.column;
    }

    fn to_next(self: *Blocks) void {
        self.at = self.next;
        self.column = self.next_column;
        self.split_tab = false;
    }

    // 往前 n 列：制表符可以只走一半
    fn skip(self: *Blocks, n: usize) void {
        var left = n;
        while (left > 0 and self.at < self.line.len) {
            if (self.line[self.at] != '\t') {
                self.split_tab = false;
                self.at += 1;
                self.column += 1;
                left -= 1;
                continue;
            }
            const tab = 4 - self.column % 4;
            self.split_tab = tab > left;
            const took = #min(tab, left);
            self.column += took;
            left -= took;
            if (!self.split_tab) self.at += 1;
        }
    }

    fn to_end(self: *Blocks) void { self.at = self.line.len; }

    // 去掉缩进以后的这一行
    fn rest(self: *const Blocks) []const u8 { return self.line[self.next..]; }

    fn space_here(self: *const Blocks) bool {
        return self.at < self.line.len and self.line[self.at] in .{ ' ', '\t' };
    }

    // ------------------------------------------------------------ 一行

    fn take(self: *Blocks, line: []const u8) void {
        self.line = line;
        self.number += 1;
        self.at = 0;
        self.column = 0;
        self.split_tab = false;
        self.kept = 1;
        while (self.kept < self.stack.items.len) : (self.kept += 1) {
            self.look();
            const f = self.fits(&self.stack.items[self.kept]);
            if (f == .done) return;
            if (f == .no) break;
        }
        var leaf = self.container().node.what in .{ .code, .html };
        while (!leaf) {
            self.look();
            const s = self.starts();
            if (s == .none) {
                self.to_next();
                break;
            }
            leaf = s == .leaf;
        }
        // 段落的下一行可以偷懒不写 >、不缩进
        if (self.stack.items.len > self.kept and !self.blank and self.tip().node.what == .paragraph)
            return self.add_line();
        self.settle();
        const c = self.tip();
        switch (c.node.what) {
            .paragraph, .code => self.add_line(),
            .html => {
                self.add_line();
                if (tag.ends_block(c.html, self.line[#min(self.at, self.line.len)..])) self.close(self.number);
            },
            .table => |aligns| {
                if (!self.blank and self.at < self.line.len) self.add_row(c.node, self.rest(), aligns.len);
            },
            else => if (self.at < self.line.len and !self.blank) {
                self.open(.paragraph);
                self.to_next();
                self.add_line();
            },
        }
    }

    // 开着的块，这一行接不接得上；接得上就走过它自己的那几个字符
    fn fits(self: *Blocks, b: *Open) Fits {
        switch (b.node.what) {
            .quote => {
                if (self.indent >= 4 or !self.rest().starts_with(">")) return .no;
                self.after_quote();
            },
            .item, .note => {
                if (self.indent >= b.inner) self.skip(b.inner)
                else if (self.blank and b.node.first != null) self.to_next() // 空行不用缩进；头一行就空着的不能再空一行
                else return .no;
            },
            .heading, .rule => return .no,
            .paragraph, .table => return if (self.blank) .no else .yes,
            .html => return if (self.blank and b.html >= 6) .no else .yes,
            .code => {
                if (b.fence == 0) {
                    if (self.indent >= 4) self.skip(4) else if (self.blank) self.to_next() else return .no;
                    return .yes;
                }
                const s = self.rest().trim_end(" \t");
                if (self.indent < 4 and s.len >= b.fence_len and s.all(|c| => c == b.fence)) {
                    self.close(self.number);
                    return .done;
                }
                for _ in [0..b.fence_in) { if (self.space_here()) self.skip(1); }
            },
            else => {},
        }
        return .yes;
    }

    fn after_quote(self: *Blocks) void {
        self.to_next();
        self.skip(1);
        if (self.space_here()) self.skip(1); // > 后面的一个空格是它的
    }

    // 这一行从这里起有没有开新的块。inside：开了、里面还能再开；leaf：开了、里面只放字
    fn starts(self: *Blocks) Starts {
        const s = self.rest();
        const c = self.container();
        if (self.indent >= 4) {
            if (self.tip().node.what == .paragraph or self.blank) return .none;
            self.skip(4);
            self.open(.{ .code = .{ .info = "", .text = "" } });
            return .leaf;
        }
        if (s.len == 0) return .none;
        switch (s[0]) {
            '>' => {
                self.after_quote();
                self.open(.quote);
                return .inside;
            },
            '#' => if (heading_mark(s)) |level| {
                self.open(.{ .heading = level });
                self.tip().text.append_slice(heading_text(s[level as usize ..]));
                self.to_end();
                return .leaf;
            },
            '`', '~' => {
                const n = run(s, s[0]);
                if (n >= 3 and (s[0] == '~' or !s[n..].contains("`"))) {
                    self.open(.{ .code = .{ .info = "", .text = "" } });
                    const b = self.tip();
                    b.fence = s[0];
                    b.fence_len = n;
                    b.fence_in = self.indent;
                    self.to_next();
                    self.skip(n);
                    return .leaf;
                }
            },
            '[' => if (self.o.github and c.node.what != .paragraph) if (note_mark(s)) |n| {
                self.open(.{ .note = .{ .name = s[2 .. n - 2], .number = 0 } });
                self.tip().inner = 4;
                self.notes.push(self.tip().node);
                self.to_next();
                self.skip(n);
                while (self.space_here()) { self.skip(1); }
                return .inside;
            },
            '<' => if (tag.starts_block(s)) |kind| {
                const lazy = self.stack.items.len > self.kept and self.tip().node.what == .paragraph;
                if (kind < 7 or (c.node.what != .paragraph and !lazy)) { // 随便一个标签打断不了段落
                    self.open(.{ .html = "" });
                    self.tip().html = kind;
                    return .leaf;
                }
            },
            else => {},
        }
        if (c.node.what == .paragraph) {
            if (s[0] in .{ '=', '-' }
                    and s.trim_end(" \t").all(|x| => x == s[0])
                    and self.underlined(if (s[0] == '=') 1 else 2))
                return .leaf;
            if (self.o.github and self.start_table(s)) return .leaf;
        }
        if (is_rule(s)) {
            self.open(.rule);
            self.to_end();
            return .leaf;
        }
        if (self.marker(c)) |m| return self.start_item(m);
        return .none;
    }

    // 段落底下画了 === 或者 ---：它是标题。开头的 [名字]: 网址 留在段落里
    fn underlined(self: *Blocks, level: u8) bool {
        self.settle();
        const p = self.tip();
        var none = Refs.init(self.a);
        var in = Inlines.init(self.a, self.o, &none);
        var n: usize = 0;
        while (in.reference(p.text.items[n..], false)) |used| n += used;
        if (n == p.text.items.len) return false;
        const h = self.node(.{ .heading = level });
        const lines = p.text.items[0..n].count("\n") as u32;
        h.line = p.node.line + lines;
        p.node.insert_after(h);
        if (n == 0) p.node.unlink() else {
            p.node.last_line = h.line - 1;
            self.pending.push(.{ .node = p.node, .text = p.text.items[0..n] });
        }
        const text = p.text.items[n..];
        p.* = .{ .node = h, .text = .from(self.a, text) };
        self.to_end();
        return true;
    }

    // 列表的记号；不是是 null。是的话走到它后面、算好里面的要缩进多少
    fn marker(self: *Blocks, c: *const Open) ?Marker {
        const s = self.rest();
        if (self.indent >= 4 or s.len == 0) return null;
        const cuts = c.node.what == .paragraph; // 打断段落的：只能从 1 数起、不能是空的
        var n: usize = 1;
        var list = ListOf{ .ordered = false, .mark = s[0] };
        if (s[0] not in .{ '-', '+', '*' }) {
            n = 0;
            while (n < s.len and s[n] >= '0' and s[n] <= '9') n += 1;
            if (n == 0 or n > 9 or n == s.len or s[n] not in .{ '.', ')' }) return null;
            list = .{ .ordered = true, .start = fmt.parse_int(u32, s[0..n], 10) catch return null, .mark = s[n] };
            if (cuts and list.start != 1) return null;
            n += 1;
        }
        if (n < s.len and s[n] not in .{ ' ', '\t' }) return null;
        if (cuts and s[n..].trim().len == 0) return null;
        const outer = self.indent;
        self.to_next();
        self.skip(n);
        const at = self.at;
        const column = self.column;
        while (self.column - column < 5 and self.space_here()) { self.skip(1); }
        const gap = self.column - column;
        if (gap >= 1 and gap < 5 and self.at < self.line.len) return Marker{ .list, .inner = outer + n + gap };
        self.at = at; // 空着的、后面是缩进的代码：只算一个空格
        self.column = column;
        self.split_tab = false;
        if (self.space_here()) self.skip(1);
        return Marker{ .list, .inner = outer + n + 1 };
    }

    fn start_item(self: *Blocks, m: Marker) Starts {
        self.settle();
        const same = if (self.tip().node.what is .list x) x.ordered == m.list.ordered and x.mark == m.list.mark
            else false;
        if (!same) self.open(.{ .list = m.list });
        self.open(.{ .item = null });
        self.tip().inner = m.inner;
        return .inside;
    }

    // ------------------------------------------------------------ 表格（GitHub 的）

    // 段落的最后一行是表头、这一行是 | --- | :-: |，格数一样：是表格
    fn start_table(self: *Blocks, s: []const u8) bool {
        if (s[0] not in .{ '|', '-', ':' }) return false;
        const aligns = delimiter_row(self.a, s) ?? return false;
        self.settle();
        const p = self.tip();
        const all = p.text.items[0 .. p.text.items.len - 1];
        const from = if (all.last_index_of("\n")) |i| i + 1 else 0;
        const head = all[from..];
        if (split_row(self.a, head).len != aligns.len or (aligns.len == 1 and !head.contains("|") and !s.contains("|")))
            return false;
        const t = self.node(.{ .table = aligns });
        t.line = self.number - 1;
        p.node.insert_after(t);
        if (from == 0) p.node.unlink() else {
            p.node.last_line = t.line - 1;
            self.pending.push(.{ .node = p.node, .text = p.text.items[0..from] });
        }
        p.* = .{ .node = t, .text = .init(self.a) };
        self.add_row(t, head, aligns.len);
        t.first.!.line = t.line;
        self.to_end();
        return true;
    }

    // 多出来的格扔掉，缺的补空的
    fn add_row(self: *Blocks, t: *Node, s: []const u8, n: usize) void {
        const r = self.node(.row);
        t.append(r);
        const cells = split_row(self.a, s);
        for i in [0..n) {
            const c = self.node(.cell);
            r.append(c);
            if (i < cells.len) self.pending.push(.{ .node = c, .text = cells[i] });
        }
    }

    // ------------------------------------------------------------ 开、关

    fn open(self: *Blocks, what: What) void {
        self.settle();
        while (!holds(self.tip().node.what, what)) { self.close(self.number - 1); }
        const n = self.node(what);
        self.tip().node.append(n);
        self.stack.push(.{ .node = n, .text = .init(self.a) });
        self.kept = self.stack.items.len;
    }

    // 这一行接不上的那几层关掉
    fn settle(self: *Blocks) void {
        while (self.stack.items.len > self.kept) { self.close(self.number - 1); }
    }

    fn add_line(self: *Blocks) void {
        const t = &self.tip().text;
        if (self.split_tab) { // 剩下的半个制表符当空格
            self.at += 1;
            t.push_n(' ', 4 - self.column % 4);
        }
        t.append_slice(self.line[self.at..]);
        t.push('\n');
    }

    // 关掉最里面的，line 是它的最后一行
    fn close(self: *Blocks, line: u32) void {
        const b = self.stack.pop().!;
        const n = b.node;
        const s = b.text.items;
        n.last_line = line;
        switch (n.what) {
            .paragraph, .heading => self.pending.push(.{ .node = n, .text = s }),
            .html => n.what = .{ .html = s.strip_suffix("\n") ?? s },
            .code => if (b.fence != 0) { // 头一行是围栏后面写的
                const i = s.index_of("\n").!;
                n.what = .{ .code = .{ .info = unescape(self.a, s[0..i].trim()), .text = s[i + 1 ..] } };
            } else {
                var end = s.len;
                while (end > 0 and s[0 .. end - 1][(s[0 .. end - 1].last_index_of("\n") ?? 0) ..].trim().len == 0)
                    end = (s[0 .. end - 1].last_index_of("\n") ?? break) + 1;
                n.what = .{ .code = .{ .info = "", .text = s[0..end] } };
                n.last_line = n.line + s[0..end].count("\n") as u32 -| 1;
            },
            .item, .note => n.last_line = if (n.last) |x| x.last_line else n.line,
            .list => |*l| {
                n.last_line = n.last.!.last_line;
                var item = n.first;
                while (item) |i| : (item = i.next) { // 项之间、项里的块之间有空行：不挨着
                    if (gap_after(i)) l.tight = false;
                    var x = i.first;
                    while (x) |y| : (x = y.next) { if (gap_after(y)) l.tight = false; }
                }
            },
            .document => n.last_line = #max(line, 1),
            else => {},
        }
    }
};

fn gap_after(n: *const Node) bool {
    return if (n.next) |x| n.last_line + 1 != x.line else false;
}

fn holds(outer: What, inner: What) bool {
    return switch (outer) {
        .document, .quote, .item, .note => inner != .item and (inner != .note or outer == .document),
        .list => inner == .item,
        else => false,
    };
}

// [^名字]: 有多长；不是是 null。名字里没有空白、方括号
fn note_mark(s: []const u8) ?usize {
    if (!s.starts_with("[^")) return null;
    const end = s.index_of_any("] \t") ?? return null;
    return if (end > 2 and s[end..].starts_with("]:")) end + 2 else null;
}

fn run(s: []const u8, c: u8) usize {
    var n: usize = 0;
    while (n < s.len and s[n] == c) n += 1;
    return n;
}

// # 到 ######，后面是空白或者到头了
fn heading_mark(s: []const u8) ?u8 {
    const n = run(s, '#');
    return if (n in [1..6] and (n == s.len or s[n] in .{ ' ', '\t' })) n as u8 else null;
}

// 标题的字：两头的空白、末尾单独的一串 # 去掉
fn heading_text(s: []const u8) []const u8 {
    const t = s.trim();
    const bare = t.trim_end("#");
    return if (bare.len == 0 or bare[^1] in .{ ' ', '\t' }) bare.trim() else t;
}

// *** --- ___：三个以上，中间可以有空白
fn is_rule(s: []const u8) bool {
    if (s[0] not in .{ '*', '-', '_' }) return false;
    var n: usize = 0;
    for c in s {
        if (c == s[0]) n += 1 else if (c not in .{ ' ', '\t' }) return false;
    }
    return n >= 3;
}

fn delimiter_row(a: mem.Allocator, s: []const u8) ?[]Align {
    var out = List(Align).init(a);
    for c in split_row(a, s) {
        const left = c.starts_with(":");
        const right = c.len > 1 and c.ends_with(":");
        const dashes = c[(if (left) 1 else 0)..(if (right) c.len - 1 else c.len)];
        if (dashes.len == 0 or !dashes.all(|x| => x == '-')) return null;
        out.push(if (left and right) .center else if (left) .left else if (right) .right else .none);
    }
    return if (out.items.len == 0) null else out.to_owned_slice();
}

// 一行里的几格：两头的 | 不算，\| 是字
fn split_row(a: mem.Allocator, line: []const u8) [][]const u8 {
    var out = List([]const u8).init(a);
    var s = line.trim();
    s = s.strip_prefix("|") ?? s;
    var cell = List(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            if (s[i + 1] != '|') cell.push('\\');
            cell.push(s[i + 1]);
            i += 1;
        } else if (s[i] == '|') {
            out.push(cell.to_owned_slice().trim());
        } else cell.push(s[i]);
    }
    if (cell.items.trim().len != 0) out.push(cell.to_owned_slice().trim());
    return out.to_owned_slice();
}

// 列表项的头一段是 [ ] 或者 [x] 开头：记在项上，字从后面起
fn task(item: *Node, p: *Node, text: []const u8) []const u8 {
    if (item.what != .item or item.first != p or p.what != .paragraph or text.len < 5) return text;
    if (text[0] != '[' or text[2] != ']' or text[3] not in .{ ' ', '\t', '\n' } or text[1] not in .{ ' ', 'x', 'X' })
        return text;
    item.what = .{ .item = text[1] != ' ' };
    return text[4..];
}
