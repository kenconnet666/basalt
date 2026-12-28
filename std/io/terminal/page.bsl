// 一整屏的格子：画的时候改格子，show 只把和上一次不一样的写出去（整屏重写会闪）
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text;
import .index.{Size, Style};

/// 一格：宽的字（中文）占两格，后面那格的 char 是 0
@derive(.eq)
pub const Cell = struct { char: u21 = ' ', style: Style = .{} };

pub const Page = struct {
    a: mem.Allocator,
    columns: u16,
    rows: u16,
    now: []Cell,
    seen: []Cell, // 终端上现在是什么样
    fresh: bool = true, // 终端上是什么样说不准：全写一遍

    pub fn init(a: mem.Allocator, s: Size) Page {
        const n = s.columns as usize * s.rows;
        var p = Page{
            .a,
            .columns = s.columns,
            .rows = s.rows,
            .now = mem.alloc(a, Cell, n),
            .seen = mem.alloc(a, Cell, n)
        };
        p.clear();
        return p;
    }

    pub fn deinit(self: *Page) void {
        mem.free(self.a, self.now);
        mem.free(self.a, self.seen);
    }

    pub fn resize(self: *Page, s: Size) void {
        const a = self.a;
        self.deinit();
        self.* = Page.init(a, s);
    }

    pub fn clear(self: *Page) void {
        self.now.fill(.{});
    }

    /// 一格放一个字；出了画面的不管
    pub fn put(self: *Page, column: i32, row: i32, char: u21, style: Style = .{}) void {
        if (column < 0 or row < 0 or column >= self.columns as i32 or row >= self.rows as i32) return;
        const at = row as usize * self.columns + column as usize;
        // 原来是宽字的一半：另一半也不要了
        if (self.now[at].char == 0 and column > 0) self.now[at - 1].char = ' ';
        const wide = text.char_width(char) == 2;
        if (wide and column + 1 >= self.columns as i32) { self.now[at] = .{ .style }; return; }
        if (column + 1 < self.columns as i32 and self.now[at + 1].char == 0 and !wide) self.now[at + 1].char = ' ';
        self.now[at] = .{ .char, .style };
        if (wide) self.now[at + 1] = .{ .char = 0, .style };
    }

    /// 从第 column 列、第 row 行（从 0 起）写一段：page.print(2, 1, .{ .bold = true }, $"score {n}")。'\n' 换到下一行、还从 column 起；
    /// 出了右边的截掉
    pub fn print(self: *Page, column: i32, row: i32, style: Style, s: fmt.Interp) void {
        var pen = Pen{ .page = self, .left = column, .column, .row, .style };
        #write(&pen, s) catch {};
    }

    /// 一块填成一样的字
    pub fn fill(self: *Page, column: i32, row: i32, columns: i32, rows: i32, char: u21, style: Style = .{}) void {
        for y in [row .. row + rows) { for x in [column .. column + columns) { self.put(x, y, char, style); } }
    }

    /// 变了的写出去
    pub fn show(self: *Page, w: io.Writer) !void {
        try w.write("\x1b[?2026h"); // 攒齐一起上屏（不认得的终端不管它）
        var style: ?Style = null;
        for y in [0 .. self.rows as usize) {
            var at: ?usize = null; // 光标现在在这一行的第几列
            for x in [0 .. self.columns as usize) {
                const i = y * self.columns + x;
                const c = self.now[i];
                if (!self.fresh and c == self.seen[i]) continue;
                self.seen[i] = c;
                if (c.char == 0) continue;
                if (at == null or at != x) try w.print($"\x1b[{y + 1};{x + 1}H");
                if (style == null or style != c.style) { try c.style.format(w); style = c.style; }
                var buf: [4]u8 = undefined;
                const n = text.encode(c.char, &buf);
                try w.write(buf[0..n]);
                at = x + (if (x + 1 < self.columns and self.now[i + 1].char == 0) 2 else 1);
            }
        }
        self.fresh = false;
        try w.write("\x1b[0m\x1b[?2026l");
    }
};

const Pen = struct {
    page: *Page,
    left: i32,
    column: i32,
    row: i32,
    style: Style,

    pub fn write(self: *Pen, bytes: []const u8) !void {
        for c in text.chars(bytes) {
            if (c == '\n') { self.row += 1; self.column = self.left; continue; }
            const wide = text.char_width(c);
            if (wide == 0) continue; // 组合符号：一格只放一个码点
            self.page.put(self.column, self.row, c as u21, self.style);
            self.column += wide;
        }
    }
};

test "画面：只写变了的格子，宽字占两格，出了边的不管" {
    const a = testing.allocator();
    var p = Page.init(a, .{ .columns = 6, .rows = 2 });
    defer p.deinit();
    var out: [512]u8 = undefined;
    var w = io.FixedWriter.init(&out);
    p.print(1, 0, .{}, $"a中{7}xyz");
    try p.show(w.writer());
    try #expect(w.written().contains("\x1b[1;1H\x1b[0m a中7x") and p.now[2].char == '中' and p.now[3].char == 0);
    w = io.FixedWriter.init(&out);
    try p.show(w.writer());
    try #expect(w.written() == "\x1b[?2026h\x1b[0m\x1b[?2026l");
    p.put(3, 0, '!', .{ .bold = true }); // 盖掉宽字的后一半：前一半变成空的
    p.put(9, 9, 'z');
    w = io.FixedWriter.init(&out);
    try p.show(w.writer());
    try #expect(w.written() == "\x1b[?2026h\x1b[1;3H\x1b[0m \x1b[0;1m!\x1b[0m\x1b[?2026l");
}

import std.core.testing;
