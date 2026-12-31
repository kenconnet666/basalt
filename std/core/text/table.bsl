//*
对齐的表（2026-12-31 自己定的）：命令行工具打一列列的结果，不用自己量哪一列多宽。

    var t = text.Table.init(a);
    defer t.deinit();
    t.head(.{ "region", "count", "sum" });
    for *r in rows { t.row(.{ r.name, r.n, fmt.grouped(r.sum) }); }
    io.print($"{t}");

    region  count      sum
    ──────  ─────  ───────
    north      12  1,204.5
    华东        3       88

一格能放什么：$"{…}" 印得出来的都行，null 是空的；不知道有几列的给一串 []const u8。宽度照终端里占的列数量（一个汉字两列）。
一列里的字全是数（带逗号、百分号、单位的 1.25s、12 MiB 也算）就靠右，别的靠左；行尾不补空格。
一格里有换行的只写第一行，后面跟 …。要给别的程序读的写 CSV（std.core.csv）、JSON，不用它。
*//
import std.core.collections.{RawList};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import .ascii;

@also_called("TextTable", "PrettyTable", "ConsoleTable", "Tabwriter", "TabWriter", "Columns", "Grid")
pub const Table = struct {
    own: mem.Arena,
    rows: RawList([]const []const u8) = .{},
    columns: RawList(Column) = .{},
    headed: bool = false, // 头一行是列名
    gap: usize = 2, // 两列之间空几格
    rule: bool = true, // 列名下面画一道

    pub fn init(a: mem.Allocator) Table {
        return .{ .own = .init(a) };
    }

    pub fn deinit(self: *Table) void {
        self.own.deinit();
    }

    /// 列名：一个元组，或者一串文字
    @also_called("header", "headers", "columns", "set_header")
    pub fn head(self: *Table, cells: $T) void {
        self.rows.insert(self.own.allocator(), 0, self.kept(cells, true));
        self.headed = true;
    }

    /// 加一行：.{ 名字, 12, x.took }，或者一串文字。各行的格数可以不一样
    @also_called("add_row", "push", "add", "append", "line")
    pub fn row(self: *Table, cells: $T) void {
        self.rows.push(self.own.allocator(), self.kept(cells, false));
    }

    pub fn is_empty(self: *const Table) bool {
        return self.rows.items.len == (self.headed as usize);
    }

    // 每一格的字，顺手记下各列的宽
    fn kept(self: *Table, cells: $T, comptime is_head: bool) []const []const u8 {
        if (comptime #type_kind(T) == .pointer) return self.kept(cells.*, is_head);
        const a = self.own.allocator();
        const tuple = comptime #type_kind(T) == .struct_;
        const out = mem.alloc(a, []const u8, if (comptime tuple) #fields(T).len else cells.len);
        if (comptime tuple) {
            for x, i in comptime cells, [0..) { out[i] = cell(a, x); }
        } else for x, i in cells, [0..) { out[i] = cell(a, x); }
        while (self.columns.items.len < out.len) self.columns.push(a, .{});
        for s, *c in out, self.columns.items[0..out.len] {
            c.wide = #max(c.wide, width(s));
            if (!is_head and s.len != 0) {
                c.words = c.words or !is_number(s);
                c.some = true;
            }
        }
        return out;
    }

    pub fn format(self: *const Table, w: io.Writer) !void {
        for r, y in self.rows.items, [0..) {
            try self.line(w, r);
            if (y != 0 or !self.headed or !self.rule) continue;
            var end = self.columns.items.len; // 一直空着的最后几列不画
            while (end != 0 and self.columns.items[end - 1].wide == 0) end -= 1;
            for *c, x in self.columns.items[0..end], [0..) {
                if (x != 0) try w.print($"{fmt.repeated(" ", self.gap)}");
                try w.print($"{fmt.repeated("─", c.wide)}");
            }
            try w.write("\n");
        }
    }

    fn line(self: *const Table, w: io.Writer, r: []const []const u8) !void {
        var end = r.len; // 行尾不补空格
        while (end != 0 and r[end - 1].len == 0) end -= 1;
        for s, x in r[0..end], [0..) {
            const c = &self.columns.items[x];
            const blank = c.wide - width(s);
            const right = c.some and !c.words;
            if (right) try w.print($"{fmt.repeated(" ", blank)}");
            try w.write(s);
            if (x + 1 != end) try w.print($"{fmt.repeated(" ", (if (right) 0 else blank) + self.gap)}");
        }
        try w.write("\n");
    }
};

// words：有不是数的；some：有不空的（都不算列名）
const Column = struct { wide: usize = 0, words: bool = false, some: bool = false };

fn cell(a: mem.Allocator, x: $T) []const u8 {
    if (comptime #type_kind(T) == .optional) {
        return if (x) |v| cell(a, v) else "";
    } else {
        const s: []const u8 = fmt.alloc_print(a, $"{x}");
        const end = s.index_of("\n") ?? return s;
        return fmt.alloc_print(a, $"{s[0..end].trim_end()} …");
    }
}

// 12、-3.5、1,204、99%、1.25s、1h02m05s、12.5 MiB：数字打头（前面能有正负号、¥、$），后面除了数字和 , . 至多四个字母（单位）
fn is_number(s: []const u8) bool {
    var rest = s;
    for sign in [_][]const u8{ "-", "+", "$", "¥", "€", "£" } { rest = rest.strip_prefix(sign) ?? rest; }
    if (rest.len == 0 or !ascii.is_digit(rest[0])) return false;
    var letters: usize = 0;
    for c, i in rest, [0..) {
        if (ascii.is_digit(c) or c in ".,") continue;
        if (c == ' ' and letters == 0 and i + 1 < rest.len and ascii.is_alpha(rest[i + 1])) continue;
        if (!ascii.is_alpha(c) and c != '%') return false;
        letters += 1;
    }
    return letters <= 4;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "对齐：数靠右、字靠左，汉字占两列，空的不占，行尾不补空格" {
    const a = testing.allocator();
    var t = Table.init(a);
    defer t.deinit();
    t.row(.{ "north", 12 as u32, fmt.grouped(1204), "ok", "" });
    t.row(.{ "华东", -3 as i32, null as ?u32, "两行\n的" });
    t.row(.{ "w", 100 as u8, 88 as f64 });
    t.head(.{ "region", "count", "sum", "note" });
    const got = fmt.alloc_print(a, $"{t}");
    defer mem.free(a, got);
    try #expect(got ==
        \\region  count    sum  note
        \\──────  ─────  ─────  ──────
        \\north      12  1,204  ok
        \\华东       -3         两行 …
        \\w         100     88
        \\
    );
}

test "一串文字当一行；没有列名、一行都没有" {
    const a = testing.allocator();
    var t = Table{ .own = .init(a), .gap = 1 };
    defer t.deinit();
    try #expect(t.is_empty());
    t.row([_][]const u8{ "a", "1.5s" });
    t.row([_][]const u8{ "bcd", "12 MiB" });
    var buf: [64]u8 = undefined;
    try #expect((try fmt.buf_print(&buf, $"{t}")) == "a     1.5s\nbcd 12 MiB\n" and !t.is_empty());
    for x in [_][]const u8{ "v1.2", "2026-01-02", "12abcde", "3 of 4", "-", "" } { try #expect(!is_number(x)); }
    for x in [_][]const u8{ "-3.5", "¥1,204.00", "99%", "1h02m05s", "12.5 MiB" } { try #expect(is_number(x)); }
}
