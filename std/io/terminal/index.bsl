//*
终端（2026-12-28 自己定的）：有多大、带颜色的字、一个键一个键地读、整屏的画面。

    io.println($"{terminal.paint("failed", .{ .fg = .red, .bold = true })} 3 tests");   // 不是终端、NO_COLOR 时就是原来的字

整屏的程序（游戏、监视器、选单）：open 以后键一按就来、不回显，画在另一张画面上，deinit 还原（panic、崩溃时也还原，话看得见）。

    var t = try terminal.open(.{});                       // 接的不是终端是 error.not_a_terminal（管道中间也要开的写 .tty）
    defer t.deinit();
    while (true) {
        t.page.clear();
        t.page.print(2, 1, .{ .bold = true }, $"score {n}");   // 第 2 列、第 1 行（从 0 起）
        try t.show();                                     // 只写变了的格子
        const e = try t.next(.from_ms(100)) ?? continue;  // null 是到时间了没动静；不写时间一直等
        if (e is .key k) if (k.is("q") or k.is("ctrl+c")) break;
    }

键的名字（Key.is）：字就是它自己，"ctrl+c" "alt+x" "shift+tab" "up" "page_down" "enter" "escape" "space" "f5"。终端只发转义序列，
ctrl+i 和 tab、ctrl+m 和 enter 分不开。窗口大小变了 page 跟着变，另外给一个 .resize。
解析照 crossterm 的表（MIT）；系统的部分在 terminal_os.windows.bsl、terminal_os.posix.bsl。
*//
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text.ascii;
import std.core.time;
import std.core.collections.{List, RawList};
import std.heap;
import ..index as out;

pub import .page.{Page, Cell};
pub import .progress.{Progress}; // 做到哪了：terminal.Progress.init("reading", .{ .total = size, .bytes = true })
pub import .keys.{Event, Key, Code, Mouse, decode};
pub import .line.{Field, LineReader, Change}; // 一行能改的字：整屏里的输入框、一问一答带历史和补全

pub const Size = struct { columns: u16, rows: u16 };

/// 终端现在多少列、多少行；标准输出接的不是终端是 null
pub fn size() ?Size {
    return os_size();
}

/// 让人打口令：prompt 写到标准错误（标准输出照样能接管道），打的字不显示，回车算完；从 a 分配，用完 mem.wipe 再放。
/// 标准输入不是终端的（脚本里 echo … |）不打提示、直接读一行；一个字没有就到头了是 error.end_of_stream
@also_called(
    "getpass", "prompt_password", "read_secret", "ask_password", "ask_secret", "password", "prompt_secret",
    "input_password",
    "read_hidden"
)
pub fn read_password(a: mem.Allocator, prompt: []const u8 = "password: ") ![]u8 {
    const echo = os_hush();
    if (echo != null) out.stderr().write(prompt) catch {};
    defer if (echo) |e| {
        os_unhush(&e);
        out.stderr().write("\n") catch {}; // 回车也没显示
    };
    return read_answer(a);
}

/// 问一句、读一行：prompt 原样写到标准错误（标准输出照样能接管道），答案去掉行尾，从 a 分配；直接回车的是 other。
/// 标准输入不是终端的不打提示、直接读一行；到头了是 error.end_of_stream
///     const name = try terminal.ask(a, "名字 [林]：", "林");
@also_called("prompt", "input", "question", "readline", "ask_line", "read_line")
pub fn ask(a: mem.Allocator, prompt: []const u8, other: []const u8 = "") ![]u8 {
    if (out.is_terminal(.stdin)) out.stderr().write(prompt) catch {};
    const said = try read_answer(a);
    if (said.len != 0 or other.len == 0) return said;
    mem.free(a, said);
    return mem.dupe(a, u8, other);
}

/// 问是不是，动手以前确认用：if (!try terminal.confirm("真的删掉 12 个文件？")) return; 后面自己带上 [y/N]，y、yes、是算是，
/// n、no、否算不是，直接回车的是 other，答别的再问一遍
@also_called("ask_yes_no", "yes_no", "are_you_sure")
pub fn confirm(prompt: []const u8, other: bool = false) !bool {
    const a = mem.c_allocator();
    while (true) {
        if (out.is_terminal(.stdin)) out.stderr().print($"{prompt} [{if (other) "Y/n" else "y/N"}] ") catch {};
        const line = try read_answer(a);
        defer mem.free(a, line);
        const said = line.trim();
        if (said.len == 0) return other;
        for x in [_][]const u8{ "y", "yes", "是" } { if (ascii.eql_ignore_case(said, x)) return true; }
        for x in [_][]const u8{ "n", "no", "否", "不" } { if (ascii.eql_ignore_case(said, x)) return false; }
    }
}

// 读一行，不带行尾。一个字节一个字节地要：后面的行留给别人读
fn read_answer(a: mem.Allocator) ![]u8 {
    var text = List(u8).init(a);
    errdefer text.deinit();
    text.ensure_capacity(256); // 平常不用再搬：搬走的那块里还留着打过的字
    while (true) {
        var c: [1]u8 = undefined;
        if (try out.stdin().read(&c) == 0) {
            if (text.items.len == 0) return error.end_of_stream;
            break;
        }
        if (c[0] == '\n') break;
        text.push(c[0]);
    }
    if (text.items.len != 0 and text.items[^1] == '\r') _ = text.pop();
    return text.to_owned_slice();
}

// ---------------------------------------------------------------- 颜色

/// 前八种照用户的终端配色，bright_ 是亮的；index 是 256 色的号，rgb 是真彩色
@derive(.eq)
pub const Color = union(enum) {
    black, red, green, yellow, blue, magenta, cyan, white,
    @also_called("bright_black", "grey", "dark_gray") gray, bright_red, bright_green, bright_yellow, bright_blue,
    bright_magenta, bright_cyan, bright_white,
    index: u8,
    rgb: [3]u8,

    /// 从文字读（配置文件、命令行里的）：red、bright_blue、bright-blue，256 色的号 208，真彩色 #ff8800；不认识的是 null
    @also_called("from_name", "from_text", "from_string", "from_str", "from_hex")
    pub fn parse(text: []const u8) ?Color {
        const s = text.trim();
        if (s.strip_prefix("#")) |hex| {
            if (hex.len != 6) return null;
            const n = fmt.parse_int(u32, hex, 16) catch return null;
            return .{ .rgb = .{ (n >> 16) as u8, (n >> 8 & 255) as u8, (n & 255) as u8 } };
        }
        if (fmt.parse_int(u8, s)) |n| return .{ .index = n } else |_| {}
        for f in #fields(Color) {
            if (comptime f.type != void) continue;
            if (same_word(s, f.name)) return #union_init(Color, f.name);
        }
        return if (same_word(s, "grey")) .gray else null;
    }

    // 不分大小写，- 当 _
    fn same_word(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        for x, y in a, b { if (ascii.to_lower(if (x == '-') '_' else x) != y) return false; }
        return true;
    }
};

@derive(.eq)
pub const Style = struct {
    fg: ?Color = null,
    bg: ?Color = null,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,

    /// 换成这个样子的转义序列（先还原再设）；什么都没设的就是还原
    pub fn format(self: Style, w: io.Writer) !void {
        try w.write("\x1b[0");
        for on, k in [_]bool{ self.bold, self.dim, self.italic, self.underline, self.reverse }, [0..) {
            if (on) try w.print($";{[_]u8{ 1, 2, 3, 4, 7 }[k]}");
        }
        if (self.fg) |c| try color(w, c, 30);
        if (self.bg) |c| try color(w, c, 40);
        try w.write("m");
    }
};

fn color(w: io.Writer, c: Color, base: u32) !void {
    switch (c) {
        .index => |i| try w.print($";{base + 8};5;{i}"),
        .rgb => |x| try w.print($";{base + 8};2;{x[0]};{x[1]};{x[2]}"),
        else => {
            const n = #tag(c) as u32;
            try w.print($";{if (n < 8) base + n else base + 60 + n - 8}");
        },
    }
}

/// 带颜色的一段字、一个数、随便什么印得出来的，放进插值里：$"{terminal.paint(name, .{ .fg = .cyan })}"；宽度、对齐、精度照常写。
/// 标准输出不是终端、NO_COLOR 时不加颜色
@also_called("colored", "colorize", "color", "styled")
pub fn paint(value: $T, style: Style) Painted(T) {
    return .{ .value, .style };
}

/// 去掉一段字里的控制码（颜色、挪光标、改标题……），只留看得见的字和换行：带颜色的输出写进日志、拿来比对、量宽度用
@also_called("strip_ansi", "strip_escapes", "strip_colors", "remove_ansi", "uncolor")
pub fn plain(a: mem.Allocator, text: []const u8) []u8 {
    var kept = List(u8).init(a);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            kept.push(text[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i == text.len) break;
        const kind = text[i];
        i += 1;
        switch (kind) {
            '[' => { // CSI：参数，到 @～~ 里的一个为止
                while (i < text.len and !(text[i] in ['@'..'~'])) i += 1;
                i += 1;
            },
            ']', 'P', 'X', '^', '_' => { // 标题、链接这些一长串的：到响铃或者 ESC \ 为止
                while (i < text.len and text[i] != 0x07 and !text[i..].starts_with("\x1b\\")) i += 1;
                i += if (i < text.len and text[i] == 0x1b) 2 else 1;
            },
            in [' '..'/'] => { // 选字符集：中间的字节，再一个结尾的
                while (i < text.len and text[i] in [' '..'/']) i += 1;
                i += 1;
            },
            else => {}
        }
    }
    return kept.to_owned_slice();
}

pub const Painted(T: type) = struct {
    value: T,
    style: Style,

    pub fn format(self: Self, w: io.Writer, spec: fmt.Spec) !void {
        const on = colored();
        if (on) try self.style.format(w);
        try fmt.write(w, self.value, spec);
        if (on) try w.write("\x1b[0m");
    }
};

/// 加不加颜色：null 是看标准输出（io.use_colors）；--color=always 这样的选项直接设它
pub var colors: ?bool = null;

fn colored() bool {
    if (colors) |x| return x;
    const on = out.use_colors(.stdout);
    colors = on;
    return on;
}

// ---------------------------------------------------------------- 整屏

pub const Options = struct {
    screen: bool = true, // 换到另一张画面、藏起光标；false 只要原样读键
    mouse: bool = false, // 鼠标的按下、松开、滚轮、按着拖
    paste: bool = true, // 粘贴的一整段当一个 .paste 给，不当一个个键
    /// 标准输入、标准输出接了管道也开：接着管道的那一头改走这个进程自己的终端（/dev/tty、CONIN$、CONOUT$）。`ls | pick | xargs rm`
    /// 里的 pick、less 这样的用它：从标准输入收东西，人在屏幕上挑，挑中的写到标准输出。默认不：`prog > 文件` 时不该占人家的屏幕
    tty: bool = false
};

pub fn open(o: Options = .{}) !Terminal {
    const before = try os_enter(o.mouse, o.tty);
    var t = Terminal{
        .before,
        .o,
        .pasted = List(u8).init(heap.gpa()),
        .page = Page.init(heap.gpa(), os_size_of(&before) ?? Size{ .columns = 80, .rows = 24 })
    };
    left_as = before;
    left_with = o;
    bs_before_report(put_back);
    t.say(if (o.screen) "\x1b[?1049h\x1b[2J\x1b[?25l" else "");
    if (o.mouse) t.say("\x1b[?1000h\x1b[?1002h\x1b[?1006h");
    if (o.paste) t.say("\x1b[?2004h");
    return t;
}

// panic、崩溃时还原用的（那时手里没有 Terminal）
var left_as: Before = undefined;
var left_with: Options = .{};

fn put_back() void {
    restore(&left_as, left_with);
}

fn restore(before: *const Before, o: Options) void {
    if (o.paste) send(before, "\x1b[?2004l");
    if (o.mouse) send(before, "\x1b[?1006l\x1b[?1002l\x1b[?1000l");
    if (o.screen) send(before, "\x1b[0m\x1b[?25h\x1b[?1049l");
    os_leave(before);
}

// 往画面那头写：标准输出，或者另外打开的终端
fn send(to: *const Before, s: []const u8) void {
    if (os_write(to, s)) return;
    const w = out.stdout();
    w.write(s) catch {};
    w.flush() catch {};
}

extern fn bs_before_report(f: ?*fn () void) void;

pub const Terminal = struct {
    before: Before,
    o: Options,
    page: Page,
    left: [256]u8 = undefined, // 读进来还没解的
    held: usize = 0,
    pasted: List(u8),
    pasting: bool = false,
    frame: RawList(u8) = .{}, // show 拼一屏用的

    pub fn deinit(self: *Terminal) void {
        bs_before_report(null);
        restore(&self.before, self.o);
        self.page.deinit();
        self.pasted.deinit();
        self.frame.deinit(heap.gpa());
    }

    fn say(self: *Terminal, s: []const u8) void { send(&self.before, s); }

    /// page 上变了的格子写到终端：拼好一次写出去。一格一写的话一屏几百次系统调用，画到一半的也看得见；
    /// Windows 的 conhost 在画的中间来了按键时，还会让那次写一直不返回（2026-12-30 抓的栈，机器忙时九成会撞上）
    pub fn show(self: *Terminal) !void {
        self.frame.clear();
        var to = out.ListWriter{ .list = &self.frame, .a = heap.gpa() };
        try self.page.show(to.writer());
        try self.write(self.frame.items);
    }

    /// 等下一件事：到时间了是 null，不写时间一直等。标准输入关了是 error.end_of_stream。
    /// .paste 的文字到下一次 next 为止有效
    pub fn next(self: *Terminal, wait: ?time.Duration = null) !?Event {
        const start = time.Instant.now();
        if (!self.pasting) self.pasted.clear();
        while (true) {
            if (self.resized()) |s| return Event{ .resize = s };
            if (self.held > 0) {
                const only_escape = self.held == 1 and self.left[0] == 0x1b;
                // 光一个 ESC：是按了 Esc，还是方向键的序列刚到了头一个字节——再等一会儿
                if (only_escape) _ = try self.fill(25);
                if (self.take()) |e| return e;
                if (self.held > 0 and !only_escape and try self.fill(25) == 0) self.drop(1); // 半截的、不认得的
                continue;
            }
            var ms: ?u32 = null;
            if (wait) |d| {
                const gone = start.elapsed();
                if (gone >= d) return null;
                ms = #min((d - gone).ms() + 1, 0x7fffffff) as u32;
            }
            _ = try self.fill(ms);
        }
    }

    /// 原样的字节，不解成键：把这个终端整个转给另一个程序时用（伪终端里的 shell、远程机器上的、录屏），读到什么就写给它什么。
    /// 没有是 0：最多等 wait，不写是四分之一秒，正好回来看一眼窗口变没变（terminal.size()）。标准输入关了是 error.end_of_stream。
    /// 打开时写 .{ .screen = false, .paste = false }：画面、粘贴的记号都归那个程序管
    @also_called("read_raw", "raw_read", "read_bytes", "get_bytes")
    pub fn read(self: *Terminal, buf: []u8, wait: time.Duration = comptime time.Duration.from_ms(250)) !usize {
        if (self.held > 0) { // next 读进来还没解的，先给
            const n = #min(self.held, buf.len);
            mem.copy(buf, self.left[0..n]);
            self.drop(n);
            return n;
        }
        return os_read(&self.before, buf, #min(wait.ms(), 250) as u32);
    }

    /// 原样写到这个终端（标准输出接了管道、用 .tty 打开的，也是写到终端上）
    pub fn write(self: *Terminal, bytes: []const u8) !void {
        if (os_write(&self.before, bytes)) return;
        const w = out.stdout();
        try w.write(bytes);
        try w.flush();
    }

    // 多读一些进来，等 ms 毫秒；返回读到几个字节
    fn fill(self: *Terminal, ms: ?u32) !usize {
        const n = try os_read(&self.before, self.left[self.held..], ms);
        self.held += n;
        return n;
    }

    fn drop(self: *Terminal, n: usize) void {
        mem.copy_forwards(self.left[0 .. self.held - n], self.left[n..self.held]);
        self.held -= n;
    }

    fn resized(self: *Terminal) ?Size {
        const s = os_size_of(&self.before) ?? return null;
        if (s.columns == self.page.columns and s.rows == self.page.rows) return null;
        self.page.resize(s);
        self.say("\x1b[2J");
        return s;
    }

    // 解出一件事；粘贴的收在 pasted 里，收完才给
    fn take(self: *Terminal) ?Event {
        while (self.held > 0) {
            if (self.pasting) {
                const got = self.left[0..self.held];
                const end = got.index_of("\x1b[201~");
                // 收尾的记号可能只到了一半：最后几个字节先留着
                const n = end ?? (if (got.last_index_of("\x1b")) |i| (if (self.held - i < 6) i else self.held)
                    else self.held);
                self.pasted.append_slice(got[0..n]);
                self.drop(if (end == null) n else n + 6);
                if (end == null) return null;
                self.pasting = false;
                return Event{ .paste = self.pasted.items };
            }
            switch (decode(self.left[0..self.held])) {
                .more => return null,
                .skip => |n| self.drop(n),
                .event => |x| { self.drop(x.used); return x.event; },
                .paste => |n| { self.drop(n); self.pasting = true; self.pasted.clear(); },
            }
        }
        return null;
    }
};

test "带颜色的字：转义序列、关掉颜色、宽度" {
    const a = testing.allocator();
    const was = colors;
    defer colors = was;
    colors = true;
    const x = fmt.alloc_print(a, $"[{paint("ab", .{ .fg = .red, .bold = true }):>4}]");
    defer mem.free(a, x);
    try #expect(x == "[\x1b[0;1;31m  ab\x1b[0m]");
    const y = fmt.alloc_print(
        a,
        $"{paint("x", .{ .fg = .bright_blue, .bg = .{ .rgb = .{ 1, 2, 3 } } })}{paint("y", .{ .fg = .{ .index = 200 } })}"
    );
    defer mem.free(a, y);
    try #expect(y == "\x1b[0;94;48;2;1;2;3mx\x1b[0m\x1b[0;38;5;200my\x1b[0m");
    colors = false;
    const z = fmt.alloc_print(a, $"[{paint("ab", .{ .fg = .red }):<4}]");
    defer mem.free(a, z);
    try #expect(z == "[ab  ]");
}

import std.core.testing;

test "Color.parse：名字、256 色的号、真彩色；不认识的是 null" {
    try #expect(Color.parse("red").! is .red
        and Color.parse("Bright-Blue").! is .bright_blue
        and Color.parse("grey").! is .gray);
    try #expect(Color.parse("208").! is .index n and n == 208);
    try #expect(Color.parse(" #ff8800").! is .rgb c and c == [_]u8{ 255, 136, 0 });
    for x in [_][]const u8{ "", "redd", "300", "#ff88", "#gg0000", "index", "rgb" } {
        try #expect(Color.parse(x) == null);
    }
}

test "plain 去掉颜色、挪光标、标题、链接，别的一个字不动" {
    const a = testing.allocator();
    for x in [_].{ []const u8, []const u8 }{
        .{ "\x1b[1;31m红\x1b[0m 字\n", "红 字\n" },
        .{ "\x1b]0;标题\x07a\x1b]8;;http://x\x1b\\链接\x1b]8;;\x1b\\b", "a链接b" },
        .{ "\x1b[?25lx\x1b(By\x1b7z\x1b", "xyz" },
        .{ "没有的", "没有的" },
        .{ "断在半截\x1b[3", "断在半截" }
    } {
        const got = plain(a, x.0);
        defer mem.free(a, got);
        try #expect(got == x.1);
    }
}
