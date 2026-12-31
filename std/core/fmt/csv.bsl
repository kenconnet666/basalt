//*
CSV（docs/std.md 第 5 节，自己写，照 RFC 4180）：一行一条，逗号隔开；带引号的格子里能有逗号、换行，引号写两遍。
按编译期反射直接读成结构体，第一行是表头、照名字对列；写出去同理。

    const rows = try csv.parse(Sale, a, text, .{});     // []Sale；字符串从 a 分配，用完 csv.free(Sale, a, rows)（或者用 Arena）
    try csv.write(w, rows, .{});                        // w 是 io.Writer；第一行写表头
    // 不知道有哪些列：一行行走，每行是一串格子（到下一次 next 为止有效）
    var r = csv.Reader.init(a, text, .{});
    defer r.deinit();
    while (try r.next()) |cells| { … cells[0] … }

格子对应的类型：字符串、整数（装不下报 overflow）、浮点、bool（true / false / 1 / 0）、枚举（成员名）、?T（空的格子是 null）、
写了 pub fn parse(s: []const u8) !T 的（time.Date、time.DateTime）。结构体有、表头没有的列：有默认值用默认值、?T 给 null，不然报
missing_column；表头多出来的列不管。每行的格数要一样（不一样报 wrong_field_count），整行空着的跳过。
出错的地方：选项里给 .diag = &d，d 里是第几行、哪一列。
*//
import std.core.collections.{RawList};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import .json;

pub const Options = struct {
    sep: u8 = ',', // 制表符隔开的写 '\t'，欧洲的 Excel 常用 ';'
    header: bool = true, // 没有表头的写 false：列照字段的先后
    trim: bool = false, // 去掉格子两边的空格（带引号的里面不动）
    crlf: bool = false, // 写：一行用 \r\n 结尾
    diag: ?*Diagnostic = null
};

/// 读的时候错在哪：第几行（从 1 数，格子里有换行的也照文件里的行数）、哪一列（表头里的名字，借着那段文字；没到列的是空的）
pub const Diagnostic = struct { line: u32 = 0, column: []const u8 = "" };

/// 一行行地读，不管类型
pub const Reader = struct {
    s: []const u8,
    i: usize = 0,
    line: u32 = 1, // 正读到第几行
    began: u32 = 1, // 给出去的那条是从第几行开始的
    o: Options,
    cells: RawList([]const u8) = .{},
    own: mem.Arena, // 引号写了两遍的格子要拆开存一份

    pub fn init(a: mem.Allocator, text: []const u8, o: Options = .{}) Reader {
        const bom = "\xef\xbb\xbf"; // Excel 存出来的开头有这三个字节
        return .{ .s = if (text.starts_with(bom)) text[3..] else text, .o, .own = .init(a) };
    }

    pub fn deinit(self: *Reader) void {
        self.cells.deinit(self.own.backing);
        self.own.deinit();
    }

    /// 下一行的格子；没有了是 null
    pub fn next(self: *Reader) !?[]const []const u8 {
        self.cells.clear();
        self.own.reset();
        while (self.i < self.s.len and (self.s[self.i] == '\n' or self.at_crlf())) self.newline(); // 空行
        if (self.i >= self.s.len) return null;
        self.began = self.line;
        while (true) {
            self.cells.push(self.own.backing, try self.cell());
            if (self.i >= self.s.len) return self.cells.items;
            if (self.s[self.i] == self.o.sep) {
                self.i += 1;
                continue;
            }
            self.newline();
            return self.cells.items;
        }
    }

    fn at_crlf(self: *const Reader) bool {
        return self.s[self.i] == '\r' and self.i + 1 < self.s.len and self.s[self.i + 1] == '\n';
    }

    fn newline(self: *Reader) void {
        self.i += if (self.s[self.i] == '\r') 2 else 1;
        self.line += 1;
    }

    // 一个格子；完了停在分隔符、换行或者末尾
    fn cell(self: *Reader) ![]const u8 {
        const s = self.s;
        if (self.o.trim) { while (self.i < s.len and s[self.i] == ' ') self.i += 1; }
        const from = self.i;
        if (from >= s.len or s[from] != '"') {
            while (self.i < s.len and s[self.i] != self.o.sep and s[self.i] != '\n' and !self.at_crlf()) self.i += 1;
            const raw = s[from..self.i];
            return if (self.o.trim) raw.trim_end() else raw;
        }
        self.i += 1;
        var doubled: usize = 0;
        while (true) : (self.i += 1) {
            if (self.i >= s.len) return self.fail(error.unclosed_quote);
            if (s[self.i] == '\n') self.line += 1;
            if (s[self.i] != '"') continue;
            if (self.i + 1 >= s.len or s[self.i + 1] != '"') break;
            doubled += 1;
            self.i += 1;
        }
        const inside = s[from + 1 .. self.i];
        self.i += 1;
        if (self.o.trim) { while (self.i < s.len and s[self.i] == ' ') self.i += 1; }
        if (self.i < s.len and s[self.i] != self.o.sep and s[self.i] != '\n' and !self.at_crlf())
            return self.fail(error.text_after_quote);
        if (doubled == 0) return inside;
        const out = mem.alloc(self.own.allocator(), u8, inside.len - doubled);
        var n: usize = 0;
        var k: usize = 0;
        while (k < inside.len) : (k += 1) {
            out[n] = inside[k];
            n += 1;
            if (inside[k] == '"') k += 1;
        }
        return out;
    }

    fn fail(self: *Reader, e: anyerror) anyerror {
        if (self.o.diag) |d| d.* = .{ .line = self.line };
        return e;
    }
};

/// 整份读成一行行的格子（头一行多半是列名），留得住：不知道有哪些列、要反复看的用它。a 给区的分配器；普通的格子借着 text
@also_called("read_rows", "rows", "to_rows", "reader_all")
pub fn read_all(@arena a: mem.Allocator, text: []const u8, o: Options = .{}) ![]const []const []const u8 {
    var out: RawList([]const []const u8) = .{};
    var r = Reader.init(a, text, o);
    while (try r.next()) |cells| {
        out.push(a, mem.dupe(a, []const u8, cells));
        r.own = .init(a); // 拆开的格子（引号写了两遍的）留给这一行，下一行另要
    }
    return out.items;
}

/// 整段读成结构体。出错时已经分配的都放掉
@also_called("load", "read", "decode", "from_csv", "deserialize")
pub fn parse(T: type, a: mem.Allocator, text: []const u8, o: Options = .{}) ![]T {
    if (comptime #type_kind(T) != .struct_)
        #compile_error($"csv.parse reads rows into a struct whose fields are the columns, not {#type_name(T)}");
    var r = Reader.init(a, text, o);
    defer r.deinit();
    var out: RawList(T) = .{};
    errdefer {
        for *x in out.items { json.free(T, a, x.*); }
        out.deinit(a);
    }
    var where: [#fields(T).len]?usize = undefined; // 每个字段在第几格
    for *w, i in &where, [0..) { w.* = i; }
    var names: []const []const u8 = &.{};
    defer {
        for n in names { mem.free(a, n); }
        mem.free(a, names);
    }
    if (o.header) {
        const head = try r.next() ?? return out.to_owned_slice(a);
        const kept = mem.alloc(a, []const u8, head.len); // 下一次 next 就没了
        for *k, h in kept, head { k.* = mem.dupe(a, u8, h.trim()); }
        names = kept;
        for f, i in #fields(T), [0..) {
            where[i] = names.index_of(f.name);
            if (where[i] == null and !#has_default(T, f.name) and #type_kind(f.type) != .optional) {
                if (o.diag) |d| d.* = .{ .line = r.began, .column = f.name };
                return error.missing_column;
            }
        }
    }
    const width: usize = if (o.header) names.len else #fields(T).len;
    while (try r.next()) |cells| {
        if (cells.len != width) {
            if (o.diag) |d| d.* = .{ .line = r.began };
            return error.wrong_field_count;
        }
        var row: T = undefined;
        var done: usize = 0;
        errdefer free_first(T, a, &row, done);
        for f, i in #fields(T), [0..) {
            if (where[i]) |k| {
                #field(row, f.name) = value(f.type, a, cells[k]) catch |e| {
                    if (o.diag) |d| d.* = .{ .line = r.began, .column = f.name };
                    return e;
                };
            } else if (comptime #has_default(T, f.name)) {
                #field(row, f.name) = json.copy(f.type, a, f.default);
            } else if (comptime #type_kind(f.type) == .optional) #field(row, f.name) = null;
            done += 1;
        }
        out.push(a, row);
    }
    return out.to_owned_slice(a);
}

// 读到一半出错的那一行：前 n 个字段已经有了
fn free_first(T: type, a: mem.Allocator, row: *const T, n: usize) void {
    for f, i in #fields(T), [0..) { if (i < n) json.free(f.type, a, #field(row, f.name)); }
}

/// 放掉 parse 给的
@releases
pub fn free(T: type, a: mem.Allocator, rows: []T) void {
    json.free([]T, a, rows);
}

fn value(T: type, a: mem.Allocator, s: []const u8) !T {
    if (comptime T == ?[]const u8 or T == ?[]u8) return if (s.len == 0) null else mem.dupe(a, u8, s) // 格子在读行的缓冲里，另存一份
    else if (comptime #type_kind(T) == .slice) {
        if (comptime #elem(T) != u8) #compile_error($"csv: a cell can't hold a {#type_name(T)}");
        return mem.dupe(a, u8, s);
    } else return fmt.parse_value(T, s);
}

/// 写成 CSV：第一行表头（.header = false 不写），一条一行。要引号的格子才加引号
@also_called("dump", "encode", "to_csv", "serialize")
pub fn write(w: io.Writer, rows: []const $T, o: Options = .{}) !void {
    const end = if (o.crlf) "\r\n" else "\n";
    if (o.header) {
        for f, i in #fields(T), [0..) {
            if (i > 0) (try w.write_byte(o.sep));
            try write_text(w, f.name, o.sep);
        }
        try w.write(end);
    }
    for *row in rows {
        for f, i in #fields(T), [0..) {
            if (i > 0) (try w.write_byte(o.sep));
            try write_cell(w, #field(row, f.name), o.sep);
        }
        try w.write(end);
    }
}

fn write_cell(w: io.Writer, v: $T, sep: u8) !void {
    if (comptime #type_kind(T) == .optional) {
        if (v) |x| try write_cell(w, x, sep);
    } else if (comptime #type_kind(T) == .slice) {
        if (comptime #elem(T) != u8) #compile_error($"csv: a cell can't hold a {#type_name(T)}");
        try write_text(w, v, sep);
    } else if (comptime #type_kind(T) == .enum_) try write_text(w, #tag_name(v), sep)
    else try w.print($"{v}");
}

/// 一个格子：里头有分隔符、引号、换行、两头是空格的加上引号
pub fn write_text(w: io.Writer, s: []const u8, sep: u8 = ',') !void {
    var plain = s.len == 0 or (s[0] != ' ' and s[^1] != ' ');
    for c in s { plain = plain and c != sep and c != '"' and c != '\n' and c != '\r'; }
    if (plain) return w.write(s);
    try w.write_byte('"');
    for c in s {
        if (c == '"') (try w.write_byte('"'));
        try w.write_byte(c);
    }
    return w.write_byte('"');
}

/// 不管类型的一行，和 Reader.next 给的一样是几个格子；结构体的整张表用 write
@also_called("Writer", "write_record", "writerow", "write_fields", "write_line", "write_cells")
pub fn write_row(w: io.Writer, cells: []const []const u8, o: Options = .{}) !void {
    for x, i in cells, [0..) {
        if (i != 0) try w.write_byte(o.sep);
        try write_text(w, x, o.sep);
    }
    try w.write(if (o.crlf) "\r\n" else "\n");
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "一行几个格子：写出去读回来一样" {
    const a = testing.allocator();
    var out = io.BytesWriter.init(a);
    defer out.deinit();
    const rows = [_][]const []const u8{ &.{ "名字", "说明", "" }, &.{ "a,b", "他说\"好\"\n第二行", " 两头空 " } };
    for r in rows { try write_row(out.writer(), r); }
    try #expect(out.data() == "名字,说明,\n\"a,b\",\"他说\"\"好\"\"\n第二行\",\" 两头空 \"\n");
    var in = Reader.init(a, out.data());
    defer in.deinit();
    for r in rows { try #expect((try in.next()).!.eql(r)); }
}

test const Kind = enum { retail, whole };
test const Sale = struct {
    date: []const u8,
    region: []const u8,
    amount: f64,
    units: ?u32 = null,
    kind: Kind = .retail
};

test "按表头读成结构体：列的次序随便、多的不管、少的用默认值；带引号的里面有逗号、换行、引号" {
    const a = testing.allocator();
    const text = "\xef\xbb\xbfregion,note,amount,date,units\r\nnorth,x,12.5,2026-01-02,3\r\n\"south, \"\"east\"\"\nside\",,7,2026-01-03,\r\n";
    const rows = try parse(Sale, a, text);
    defer free(Sale, a, rows);
    try #expect(rows.len == 2 and rows[0].region == "north" and rows[0].amount == 12.5 and rows[0].units.! == 3);
    try #expect(rows[1].region == "south, \"east\"\nside" and rows[1].units == null and rows[1].kind == .retail);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try write(w.writer(), rows);
    try #expect(out.items == "date,region,amount,units,kind\n2026-01-02,north,12.5,3,retail\n2026-01-03,\"south, \"\"east\"\"\nside\",7,,retail\n");
    const back = try parse(Sale, a, out.items); // 写出去的读得回来
    defer free(Sale, a, back);
    try #expect(back.len == 2 and back[1].region == rows[1].region);
}

test "read_all：每一行的格子都留得住，引号写了两遍的也是；空的一行也没有" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const rows = try read_all(arena.allocator(), "a,b\n\"x \"\"1\"\"\",2\r\n\"y \"\"2\"\"\",\"3,4\"\n");
    try #expect(rows.len == 3
        and rows[0][1] == "b"
        and rows[1][0] == "x \"1\""
        and rows[2][0] == "y \"2\""
        and rows[2][1] == "3,4");
    try #expect((try read_all(arena.allocator(), "")).len == 0);
}

test "没有表头照字段的次序；制表符隔开；两边的空格；空行跳过" {
    const a = testing.allocator();
    const P = struct { x: i32, y: i32, on: bool };
    const rows = try parse(P, a, "1\t 2 \ttrue\n\n-3\t4\t0", .{ .sep = '\t', .header = false, .trim = true });
    defer free(P, a, rows);
    try #expect(rows.len == 2 and rows[0].y == 2 and rows[0].on and rows[1].x == -3 and !rows[1].on);
}

test "错的说在哪一行哪一列，分配了的都放掉" {
    const a = testing.allocator();
    var d = Diagnostic{};
    const bad = [_].{ []const u8, anyerror, u32, []const u8 }{
        .{ "date,region,amount\n1,\"a\nb\",2\n3,c,x", error.invalid_number, 4, "amount" },
        .{ "date,region\n1,2", error.missing_column, 1, "amount" },
        .{ "date,region,amount\n1,2", error.wrong_field_count, 2, "" },
        .{ "date,region,amount\n1,\"2", error.unclosed_quote, 2, "" },
        .{ "date,region,amount\n1,\"2\"x,3", error.text_after_quote, 2, "" },
        .{ "date,region,amount,kind\n1,2,3,none", error.unknown_name, 2, "kind" }
    };
    for b in &bad {
        d = .{};
        if (parse(Sale, a, b.0, .{ .diag = &d })) |rows| {
            free(Sale, a, rows);
            return error.should_fail;
        } else |e| try #expect(e == b.1 and d.line == b.2 and d.column == b.3);
    }
}
