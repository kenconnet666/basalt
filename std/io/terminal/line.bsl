//*
一行能改的字（2027-01-02 自己定的）：整屏程序里的输入框用 Field，一问一答的程序（聊天、计算器、调试器）用 LineReader。
键照 readline / 终端里的习惯：左右、Home、End、Ctrl+A / E，Ctrl+← / → 和 Alt+B / F 按词走，Ctrl+W 删到空白、Alt+退格删一个词，
Ctrl+U / K 删到头、删到尾。

```basalt
var in = terminal.LineReader.init(a);
// 用完后调用 in.deinit()，提前返回也要释放。
while (try in.ask("> ")) |line| {           // Ctrl+D、连着两次 Ctrl+C 是 null；line 到下一次 ask 为止有效
    …
}
```

标准输入不是终端的（脚本、管道里喂进来的）不打提示、不认键，一行一行照读——同一段代码两种都对。
*//
import std.core.collections.{List};
import std.core.fmt;
import std.core.io as streams;
import std.core.mem;
import std.core.seq;
import std.core.text;
import std.core.text.ascii;
import ..fs.{Io, read_file, write_file};
import ..index as out;
import .index.{open, size, Style, Terminal};
import .keys.{Event};
import .page.{Page};

/// 一个键、一段粘贴给了 Field 以后：不归它管、只挪了光标、字变了
pub const Change = enum { none, moved, text };

pub const Field = struct {
    text: List(u8),
    at: usize = 0, // 光标在第几个字节
    from: usize = 0, // 画得窄时左边藏了几个字节

    pub fn init(a: mem.Allocator, s: []const u8 = "") Field {
        var f = Field{ .text = List(u8).init(a) };
        f.set(s);
        return f;
    }

    pub fn deinit(self: *Field) void { self.text.deinit(); }

    /// 整个换掉，光标到末尾
    @also_called("clear", "reset", "replace")
    pub fn set(self: *Field, s: []const u8) void {
        self.text.clear();
        self.at = 0;
        self.from = 0;
        self.insert(s);
    }

    /// 在光标那里打进去一段。一行的字：换行、制表当空格，别的控制字符不要
    pub fn insert(self: *Field, s: []const u8) void {
        for piece, i in s.split_any("\r\n\t"), [0 as usize ..) {
            if (i > 0) self.put(" ");
            var from: usize = 0;
            for c, k in piece, [0 as usize ..) {
                if (c >= 0x20 and c != 0x7f) continue;
                self.put(piece[from..k]);
                from = k + 1;
            }
            self.put(piece[from..]);
        }
    }

    fn put(self: *Field, s: []const u8) void {
        self.text.insert_slice(self.at, s);
        self.at += s.len;
    }

    // 光标和 to 之间的删掉，光标停在靠前的那头
    fn cut(self: *Field, to: usize) Change {
        if (to == self.at) return .moved;
        const from = #min(to, self.at);
        self.text.remove_range(from, #max(to, self.at) - from);
        self.at = from;
        return .text;
    }

    fn go(self: *Field, to: usize) Change {
        self.at = to;
        return .moved;
    }

    /// 归它管的做了。回车、上下、Tab、Ctrl+C 这些不归它，是 none
    @also_called("on_event", "on_key", "update", "input")
    pub fn handle(self: *Field, e: Event) Change {
        const k = switch (e) {
            .key => |k| k,
            .paste => |s| { self.insert(s); return .text; },
            else => return .none
        };
        const s = self.text.items;
        if (k.typed()) |c| {
            var b: [4]u8 = undefined;
            self.put(b[0..text.encode(c, &b)]);
            return .text;
        }
        if (k.is("left") or k.is("ctrl+b")) return self.go(self.at - text.last_grapheme(s[0..self.at]).len);
        if (k.is("right") or k.is("ctrl+f")) return self.go(self.at + first(s[self.at..]));
        if (k.is("ctrl+left") or k.is("alt+left") or k.is("alt+b")) return self.go(word_before(s, self.at));
        if (k.is("ctrl+right") or k.is("alt+right") or k.is("alt+f")) return self.go(word_after(s, self.at));
        if (k.is("home") or k.is("ctrl+a")) return self.go(0);
        if (k.is("end") or k.is("ctrl+e")) return self.go(s.len);
        if (k.is("backspace") or k.is("ctrl+h") or k.is("shift+backspace"))
            return self.cut(self.at - text.last_grapheme(s[0..self.at]).len);
        if (k.is("delete") or k.is("ctrl+d")) return self.cut(self.at + first(s[self.at..]));
        if (k.is("ctrl+w")) return self.cut(blank_before(s, self.at));
        if (k.is("alt+backspace") or k.is("ctrl+backspace")) return self.cut(word_before(s, self.at));
        if (k.is("alt+d") or k.is("ctrl+delete")) return self.cut(word_after(s, self.at));
        if (k.is("ctrl+u")) return self.cut(0);
        if (k.is("ctrl+k")) return self.cut(s.len);
        return .none;
    }

    /// 占 wide 列时看得见的那一段、光标在它的第几列。字比地方长的跟着光标走
    pub fn visible(self: *Field, wide: usize) .{ []const u8, usize } {
        const s = self.text.items;
        if (self.at < self.from) self.from = self.at;
        while (text.width(s[self.from..self.at]) >= #max(wide, 1)) self.from += first(s[self.from..]);
        return .{ text.clip_width(s[self.from..], wide), text.width(s[self.from..self.at]) };
    }

    /// 画在 page 上第 column 列、第 row 行，占 wide 列；光标那一格反过来
    pub fn draw(self: *Field, page: *Page, column: i32, row: i32, wide: usize, style: Style = .{}) void {
        const shown = self.visible(wide);
        page.fill(column, row, wide as i32, 1, ' ', style);
        page.print(column, row, style, $"{shown.0}");
        const under = self.text.items[self.at..];
        const on = Style{ ..style, .reverse = !style.reverse };
        const c = if (under.len == 0 or shown.1 >= wide) " " else under[0..first(under)];
        page.print(column + shown.1 as i32, row, on, $"{c}");
    }
};

// 开头那个看得见的字有几个字节
fn first(s: []const u8) usize {
    var it = text.graphemes(s);
    return (it.next() ?? "").len;
}

fn in_word(c: u8) bool { return ascii.is_alnum(c) or c == '_' or c >= 0x80; }

fn word_before(s: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and !in_word(s[i - 1])) i -= 1;
    while (i > 0 and in_word(s[i - 1])) i -= 1;
    return i;
}

fn word_after(s: []const u8, at: usize) usize {
    var i = at;
    while (i < s.len and !in_word(s[i])) i += 1;
    while (i < s.len and in_word(s[i])) i += 1;
    return i;
}

fn blank_before(s: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and s[i - 1] == ' ') i -= 1;
    while (i > 0 and s[i - 1] != ' ') i -= 1;
    return i;
}

/// 一问一答地读一行行：能改、上下翻以前打过的（先打几个字的，只翻那样开头的）、Ctrl+R 找以前打过的、Tab 补全。用法见文件头。
/// 两问之间终端是平常的样子：程序干自己的活时按 Ctrl+C 照样能停掉它
pub const LineReader = struct {
    a: mem.Allocator,
    history: List([]u8),
    keep: usize = 1000, // 最多记几条
    /// Tab：光标前面的整段给它，它往 out 里放正在打的那个词能补成的（不用管哪个对得上；后面要跟空格的自己带上），返回那个词从第几个
    /// 字节起。只有一个就补上，几个的补到一样的地方、再按一次列出来。没写的 Tab 不做事
    ///     in.complete = |head, out| => { out.append_slice(&.{ "help ", "quit" }); return 0; };
    complete: ?Fn([]const u8, *List([]const u8)) usize = null,
    field: Field,
    line: List(u8), // 上一次给出去的
    left: [256]u8 = undefined, // 打得快、先到了的键：留给下一次
    held: usize = 0,
    plain: ?*Plain = null, // 不是终端的

    pub fn init(a: mem.Allocator) LineReader {
        return .{ .a, .history = List([]u8).init(a), .field = Field.init(a), .line = List(u8).init(a) };
    }

    pub fn deinit(self: *LineReader) void {
        for s in self.history.items { mem.free(self.a, s); }
        self.history.deinit();
        self.field.deinit();
        self.line.deinit();
        if (self.plain) |p| mem.destroy(self.a, p);
    }

    /// 问一句、读一行（没有行尾）；到头了（空行上按 Ctrl+D、连着按两次 Ctrl+C、文件完了）是 null。按一次 Ctrl+C 是这行不要了、重来
    @also_called("readline", "read_line", "input", "prompt", "next")
    pub fn ask(self: *LineReader, prompt: []const u8 = "> ") !?[]const u8 {
        if (!out.is_terminal(.stdin) or !out.is_terminal(.stdout)) {
            if (!out.is_terminal(.stdin)) return self.ask_plainly();
            try say(prompt); // 打字的是人、输出接走了：提示照打
            return self.ask_plainly();
        }
        var t = try open(.{ .screen = false });
        defer t.deinit();
        t.left = self.left;
        t.held = self.held;
        defer { self.left = t.left; self.held = t.held; }
        self.field.set("");
        var past = self.history.items.len; // 翻到第几条；等于长度是正在打的
        var stem = List(u8).init(self.a); // 开始翻的时候打着的
        defer stem.deinit();
        var tabs: u32 = 0;
        var stops: u32 = 0; // 连着按了几次 Ctrl+C
        var after: ?Event = null; // 找完以后按的那个键
        while (true) {
            // 已经到手的键（打得快、粘贴、机器忙时一来一串）都处理完再画：一个键画一遍的话，光等控制台应声就比打字还慢
            var got = mem.replace(&after, null) ?? (try t.next(.from_ms(0)));
            const drawn = got == null;
            if (drawn) { try self.draw(prompt); got = try t.next(); }
            const e = got ?? continue;
            const k = if (e is .key k) k else { _ = self.field.handle(e); continue; };
            // 这几个键之后光标就离开这一行了：画面上得是全的
            if (!drawn and (k.is("enter") or k.is("ctrl+j") or k.is("ctrl+c") or k.is("ctrl+d") or k.is("tab")))
                try self.draw(prompt);
            tabs = if (k.is("tab")) tabs + 1 else 0;
            if (k.is("enter") or k.is("ctrl+j")) {
                try say("\r\n");
                self.remember(self.field.text.items);
                self.line.clear();
                self.line.append_slice(self.field.text.items);
                return self.line.items;
            }
            const empty = self.field.text.items.len == 0;
            const was = stops;
            stops = if (k.is("ctrl+c")) stops + 1 else 0;
            if (stops > 0 or k.is("ctrl+d") and empty) {
                try say(if (stops > 0) "^C\r\n" else "\r\n");
                if (stops == 0 or empty and was > 0) return null;
                self.field.set("");
                past = self.history.items.len;
            } else if (k.is("up") or k.is("down") or k.is("ctrl+p") or k.is("ctrl+n")) {
                const back = k.is("up") or k.is("ctrl+p");
                if (past == self.history.items.len) { stem.clear(); stem.append_slice(self.field.text.items); }
                if (self.turn(past, back, stem.items)) |to| {
                    past = to;
                    self.field.set(if (to == self.history.items.len) stem.items else self.history.items[to]);
                }
            } else if (k.is("ctrl+r")) {
                after = try self.look_back(&t);
                past = self.history.items.len;
            } else if (k.is("ctrl+l")) try say("\x1b[H\x1b[2J")
            else if (k.is("tab")) try self.fill_in(tabs)
            else if (self.field.handle(e) == .text) past = self.history.items.len;
        }
    }

    // 从第 at 条往前（往后）找 stem 开头的、和现在显示的不一样的；没有是 null，往后翻完了是长度（回到正在打的）
    fn turn(self: *const LineReader, at: usize, back: bool, stem: []const u8) ?usize {
        const all = self.history.items;
        var i = at;
        while (if (back) i > 0 else i < all.len) {
            i = if (back) i - 1 else i + 1;
            if (i == all.len) return i;
            if (all[i].starts_with(stem) and (at == all.len or all[i] != all[at])) return i;
        }
        return null;
    }

    // Ctrl+R：倒着找里面有这几个字的（同 readline）。接着打是越找越准，再按 Ctrl+R 是更早的；Esc、Ctrl+G 算了，回到本来打着的；
    // 别的键——回车、左右——是就用它，交回去照平常的做
    fn look_back(self: *LineReader, t: *Terminal) !?Event {
        const all = self.history.items;
        var want = List(u8).init(self.a);
        defer want.deinit();
        const was = mem.dupe(self.a, u8, self.field.text.items);
        defer mem.free(self.a, was);
        var at = all.len; // 找到第几条；等于长度是还没有
        while (true) {
            const lost = want.items.len > 0 and at == all.len;
            const prompt = fmt.alloc_print(self.a, $"({if (lost) "nothing like" else "back to"} '{want.items}') ");
            defer mem.free(self.a, prompt);
            try self.draw(prompt);
            const e = (try t.next()) ?? continue;
            const k = switch (e) {
                .key => |k| k,
                .paste => |s| {
                    want.append_slice(s);
                    at = self.holding(all.len, want.items) ?? all.len;
                    self.show(at, want.items);
                    continue;
                },
                else => continue
            };
            if (k.typed()) |c| {
                var b: [4]u8 = undefined;
                want.append_slice(b[0..text.encode(c, &b)]);
                at = self.holding(#min(at + 1, all.len), want.items) ?? all.len; // 正看着的这条还对得上就留在它上面
            } else if (k.is("backspace") or k.is("ctrl+h")) {
                want.truncate(want.items.len - text.last_grapheme(want.items).len);
                at = self.holding(all.len, want.items) ?? all.len;
            } else if (k.is("ctrl+r")) {
                at = self.holding(at, want.items) ?? at;
            } else if (k.is("esc") or k.is("ctrl+g")) {
                self.field.set(was);
                return null;
            } else return e;
            self.show(at, want.items);
        }
    }

    // 第 before 条以前、里面有 want 的，离得最近的那条；和第 before 条一样的跳过
    fn holding(self: *const LineReader, before: usize, want: []const u8) ?usize {
        const all = self.history.items;
        if (want.len == 0) return null;
        for i in seq.range_down(0, before) {
            if (all[i].contains(want) and (before == all.len or all[i] != all[before])) return i;
        }
        return null;
    }

    // 找到的放进来，光标停在对上的地方
    fn show(self: *LineReader, at: usize, want: []const u8) void {
        if (at == self.history.items.len) return;
        self.field.set(self.history.items[at]);
        self.field.at = self.field.text.items.index_of(want) ?? 0;
    }

    fn fill_in(self: *LineReader, tabs: u32) !void {
        const ask = self.complete ?? return;
        const head = self.field.text.items[0..self.field.at];
        var all = List([]const u8).init(self.a);
        defer all.deinit();
        const word = head[#min(ask(head, &all), head.len)..];
        var fit: usize = 0; // 对得上的挪到前面
        for s, i in all.items, [0..) { if (s.starts_with(word)) { all.items.swap(fit, i); fit += 1; } }
        if (fit == 0) return;
        var same = all.items[0];
        for s in all.items[1..fit] {
            var n: usize = 0;
            while (n < #min(same.len, s.len) and same[n] == s[n]) n += 1;
            same = same[0..n];
        }
        if (same.len > word.len) self.field.insert(same[word.len..]);
        if (fit > 1 and tabs > 1) { // 再按一次：列出来
            const list = all.items[0..fit].join(self.a, "  ");
            defer mem.free(self.a, list);
            const frame = fmt.alloc_print(self.a, $"\r\n{list}\r\n");
            defer mem.free(self.a, frame);
            try say(frame);
        }
    }

    fn draw(self: *LineReader, prompt: []const u8) !void {
        const wide = if (size()) |s| s.columns as usize else 80;
        const room = wide -| text.width(prompt) -| 1;
        const shown = self.field.visible(#max(room, 1));
        const to = text.width(prompt) + shown.1;
        // 拼好一次写出去：写控制台是一问一答，分几次写就等几次
        const frame = fmt.alloc_print(self.a, $"\r{prompt}{shown.0}\x1b[K\r{if (to > 0) $"\x1b[{to}C" else ""}");
        defer mem.free(self.a, frame);
        try say(frame);
    }

    /// 记进历史：空的、和上一条一样的不记
    pub fn remember(self: *LineReader, s: []const u8) void {
        if (s.trim().len == 0) return;
        if (self.history.last()) |x| if (x == s) return;
        if (self.history.items.len >= self.keep) mem.free(self.a, self.history.remove(0));
        self.history.push(mem.dupe(self.a, u8, s));
    }

    /// 上次存的历史读回来（一行一条）；没有这个文件不算错
    pub fn load(self: *LineReader, fs: Io, path: []const u8) !void {
        const all = read_file(fs, self.a, path) catch |e| return if (e == error.not_found) {} else e;
        defer mem.free(self.a, all);
        for s in all.lines() { self.remember(s); }
    }

    pub fn save(self: *const LineReader, fs: Io, path: []const u8) !void {
        var all = List(u8).init(self.a);
        defer all.deinit();
        for s in self.history.items { all.print($"{s}\n"); }
        try write_file(fs, path, all.items);
    }

    /// 不打提示、不认键，标准输入里的下一行（--batch、脚本）；到头了是 null
    pub fn ask_plainly(self: *LineReader) !?[]const u8 {
        const p = self.plain ?? {
            const p = mem.create(self.a, Plain);
            p.in = streams.BufferedReader.init(out.stdin(), &p.buf);
            self.plain = p;
            return self.ask_plainly();
        };
        self.line.clear();
        self.line.append_slice((try p.in.take_line()) ?? return null);
        return self.line.items;
    }
};

const Plain = struct { buf: [4096]u8, in: streams.BufferedReader };

fn say(s: []const u8) !void {
    const w = out.stdout();
    try w.write(s);
    try w.flush();
}

import std.core.testing;
import .keys.{decode};

// 一串字节当键给它
fn type_in(f: *Field, keys: []const u8) Change {
    var rest = keys;
    var last: Change = .none;
    while (rest.len > 0) {
        switch (decode(rest)) {
            .event => |x| { last = f.handle(x.event); rest = rest[x.used..]; },
            else => return .none
        }
    }
    return last;
}

test "打字、挪光标、退格、删词、删到头删到尾" {
    var f = Field.init(testing.allocator());
    defer f.deinit();
    try #expect(type_in(&f, "hello wörld") == .text and f.text.items == "hello wörld" and f.at == f.text.items.len);
    try #expect(type_in(&f, "\x1b[D\x1b[D\x1b[D\x1b[D") == .moved and f.text.items[f.at..] == "örld"); // ← 四次
    _ = type_in(&f, "\x7fW");
    try #expect(f.text.items == "hello Wörld");
    _ = type_in(&f, "\x1b[1;5D\x1b[1;5D"); // Ctrl+← 两次：到头
    try #expect(f.at == 0);
    _ = type_in(&f, "\x1bf,\x1b[3~");
    try #expect(f.text.items == "hello,Wörld");
    _ = type_in(&f, "\x05 a b\x17\x17");
    try #expect(f.text.items == "hello,Wörld ");
    _ = type_in(&f, "\x1b\x7f");
    try #expect(f.text.items == "hello,");
    _ = type_in(&f, "\x1b[D\x0b");
    try #expect(f.text.items == "hello" and type_in(&f, "\x15") == .text and f.text.items == "");
    try #expect(type_in(&f, "\r") == .none and type_in(&f, "\x03") == .none and type_in(&f, "\x1b[A") == .none);
    f.insert("一\n二\t三\x07");
    try #expect(f.text.items == "一 二 三");
    _ = type_in(&f, "\x7f\x7f");
    try #expect(f.text.items == "一 二");
}

test "地方窄：看得见的那段跟着光标走，宽的字不切开" {
    var f = Field.init(testing.allocator(), "0123456789");
    defer f.deinit();
    try #expect(f.visible(6) == .{ "56789" as []const u8, 5 as usize });
    _ = f.handle(.{ .key = .{ .code = .home } });
    try #expect(f.visible(6) == .{ "012345" as []const u8, 0 as usize });
    f.set("你好世界");
    const shown = f.visible(5);
    try #expect(shown.0 == "世界" and shown.1 == 4);
}

test "翻历史：只翻这样开头的，翻过头回到正在打的；存了读得回来" {
    const a = testing.allocator();
    var r = LineReader.init(a);
    defer r.deinit();
    for s in [_][]const u8{ "git log", "ls", "git log", "git log", "", "git diff" } { r.remember(s); }
    try #expect(r.history.items.len == 4);
    try #expect(r.turn(4, true, "git") == 3 and r.turn(3, true, "git") == 2 and r.turn(2, true, "git") == null); // 一样的跳过
    try #expect(r.turn(2, false, "git") == 3 and r.turn(3, false, "git") == 4 and r.turn(4, true, "nope") == null);
    try #expect(r.holding(4, "log") == 2
        and r.holding(2, "log") == null
        and r.holding(4, "i") == 3
        and r.holding(3, "i") == 2);
    var tmp = try out.TempDir.create(a, "history");
    defer tmp.deinit();
    const path = tmp.file(a, "h.txt");
    defer mem.free(a, path);
    const fs = out.blocking();
    try r.load(fs, path); // 还没有：不算错
    try r.save(fs, path);
    var again = LineReader.init(a);
    defer again.deinit();
    try again.load(fs, path);
    try #expect(again.history.items.len == 4 and again.history.items[1] == "ls");
}
