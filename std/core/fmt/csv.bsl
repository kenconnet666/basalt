//*
CSV（docs/std.md 第 5 节，自己写，照 RFC 4180）：一行一条，逗号隔开；带引号的格子里能有逗号、换行，引号写两遍。
按编译期反射直接读成结构体，第一行是表头、照名字对列；写出去同理。

    const rows = try csv.parse(Sale, a, text, .{});     // []Sale；字符串从 a 分配，用完 csv.free(Sale, a, rows)（或者用 Arena）
    try csv.write(w, rows, .{});                        // w 是 io.Writer；第一行写表头
    const text = try csv.to_text(a, rows);              // 要一整串的：写文件 io.write_atomic(fs, a, "out.csv", text)
    // 不知道有哪些列：一行行走，每行是一串格子（到下一次 next 为止有效）
    var r = csv.Reader.init(a, text, .{});
    defer r.deinit();
    while (try r.next()) |cells| { … cells[0] … }
    // 几个 GB 的文件、管道里一行行来的：不整份放进内存
    var rows = csv.Rows(Sale).init(.from_reader(a, in.reader()));    // in 是 file.reader(fs, &buf)、io.stdin() 这些
    defer rows.deinit();
    while (try rows.next()) |x| { sum += x.amount; }

格子对应的类型：字符串、整数（装不下报 overflow）、浮点、bool（true / false / 1 / 0）、枚举（成员名）、?T（空的格子是 null）、
写了 pub fn parse(s: []const u8) !T 的（time.Date、time.DateTime）。结构体有、表头没有的列：有默认值用默认值、?T 给 null，不然报
missing_column；表头多出来的列不管；上面有几行说明的，列名都在的那一行才算表头（往下找 40 行）。每行的格数要一样（不一样报 wrong_field_count），整行空着的跳过。
给人看的数（银行、Excel 导出的 "1,200.50"、"¥18.90"）写 .loose_numbers = true 才认。出错的地方：选项里给 .diag = &d，d 里是第几行、哪一列、那格写的什么。
*//
import std.core.collections.{List, RawList};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text.{clip};
import std.core.text.ascii;
import .json;

pub const Options = struct {
    sep: u8 = ',', // 制表符隔开的写 '\t'，欧洲的 Excel 常用 ';'
    header: bool = true, // 没有表头的写 false：列照字段的先后
    trim: bool = false, // 去掉格子两边的空格（带引号的里面不动）
    crlf: bool = false, // 写：一行用 \r\n 结尾
    /// 读：给人看的数也认——千分位（逗号隔三位：1,200.50）、前后的货币符号和空格（¥18.90、18.90 元）、括号括着的负数。
    /// 默认不认：德国人写的 1,200 是一点二，悄悄读成一千二更糟
    @also_called("thousands", "grouping", "money", "number_style")
    loose_numbers: bool = false,
    diag: ?*Diagnostic = null
};

/// 读的时候错在哪：第几行（从 1 数，格子里有换行的也照文件里的行数）、哪一列（表头里的名字，借着那段文字；没到列的是空的）、那格写的什么
pub const Diagnostic = struct {
    line: u32 = 0, column: []const u8 = "", buf: [64]u8 = undefined, len: u8 = 0,

    /// 那一格写的什么（太长的只留开头）；不是某一格的错（缺列、格数不对）是空的
    pub fn cell(self: *const Diagnostic) []const u8 { return self.buf[0..self.len]; }
};

/// 一行行地读，不管类型
pub const Reader = struct {
    s: []const u8,
    i: usize = 0,
    line: u32 = 1, // 正读到第几行
    began: u32 = 1, // 给出去的那条是从第几行开始的
    o: Options,
    cells: RawList([]const u8) = .{},
    own: mem.Arena, // 引号写了两遍的格子要拆开存一份
    from: ?io.Reader = null, // 边读边拆的从哪来；s 是收到 room 里的那段
    room: []u8 = &.{},
    ended: bool = true, // 后面没有了
    broke: u32 = 0, // 错在第几行
    whole: bool = false, // 刚拆的这条有结论了：看到了行尾，或者错在中间；收到的末尾上断开的不算，后面可能还有

    const bom = "\xef\xbb\xbf"; // Excel 存出来的开头有这三个字节

    pub fn init(a: mem.Allocator, text: []const u8, o: Options = .{}) Reader {
        return .{ .s = text.strip_prefix(bom) ?? text, .o, .own = .init(a) };
    }

    /// 边读边拆：内存里只有正在拆的那一块（一条比它长时才变大）。一条的行尾到了就给，不等后面的
    @also_called("stream", "open", "from_stream", "init_reader", "from_file")
    pub fn from_reader(a: mem.Allocator, from: io.Reader, o: Options = .{}) Reader {
        return .{ .s = "", .o, .own = .init(a), .from, .ended = false };
    }

    pub fn deinit(self: *Reader) void {
        const a = self.own.backing;
        self.cells.deinit(a);
        mem.free(a, self.room);
        self.own.deinit();
    }

    /// 下一行的格子；没有了是 null。到下一次 next 为止有效，要留着的自己抄一份（整份都要留的用 csv.read_all）
    @until_next_call
    pub fn next(self: *Reader) !?[]const []const u8 {
        if (self.room.len == 0 and !self.ended) {
            while (self.s.len < bom.len and !self.ended) try self.fill();
            if (self.s.starts_with(bom)) self.i = bom.len;
        }
        while (true) {
            const at = self.i;
            const line = self.line;
            const got = self.record();
            if (self.ended or self.whole) {
                if (self.o.diag == null) { if (got) |_| {} else |_| tell(&.{ .line = self.broke }); } // main 带着错误退出时说在哪
                return got;
            }
            self.i = at; // 这条还没收全：再收一些，从它的开头重来
            self.line = line;
            try self.fill();
        }
    }

    // 再收一些：用过的挪走；一条就占满了的翻倍
    fn fill(self: *Reader) !void {
        const a = self.own.backing;
        const left = self.s.len - self.i;
        if (left == self.room.len) self.room = mem.realloc(a, self.room, #max(64 * 1024, left * 2))
        else if (self.i != 0) mem.move(self.room[0..left], self.room[self.i..][0..left]);
        const n = try self.from.!.read(self.room[left..]);
        self.s = self.room[0 .. left + n];
        self.i = 0;
        self.ended = n == 0;
    }

    fn record(self: *Reader) !?[]const []const u8 {
        self.whole = false;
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
            self.whole = true;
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
        const opened = self.line;
        var doubled: usize = 0;
        while (true) : (self.i += 1) {
            if (self.i >= s.len) return self.fail(error.unclosed_quote, opened); // 说引号从哪行开始，不说文件的最后一行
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
            return self.fail(error.text_after_quote, self.line);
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

    fn fail(self: *Reader, e: anyerror, line: u32) anyerror {
        self.whole = self.i + 1 < self.s.len;
        self.broke = line;
        if (self.o.diag) |d| d.* = .{ .line };
        return e;
    }
};

/// 整份读成一行行的格子（头一行多半是列名），留得住：不知道有哪些列、要反复看的用它。a 给区的分配器；普通的格子借着 text
@also_called("read_rows", "rows", "to_rows", "reader_all")
@allow(.dangling) // 拆开的格子在 r.own 里，下面换了一个新的，旧的留给这一行
pub fn read_all(@arena a: mem.Allocator, text: []const u8, o: Options = .{}) ![]const []const []const u8 {
    var out: RawList([]const []const u8) = .{};
    var r = Reader.init(a, text, o);
    while (try r.next()) |cells| {
        out.push(a, mem.dupe(a, []const u8, cells));
        r.own = .init(a); // 拆开的格子（引号写了两遍的）留给这一行，下一行另要
    }
    return out.items;
}

/// 整段读成结构体，列照表头里的名字对；表头上面有说明的（银行、微信导出的）自己往下找。出错时已经分配的都放掉
@also_called("load", "read", "decode", "from_csv", "deserialize")
pub fn parse(T: type, a: mem.Allocator, text: []const u8, o: Options = .{}) ![]T {
    if (comptime #type_kind(T) != .struct_)
        #compile_error($"csv.parse reads rows into a struct whose fields are the columns, not {#type_name(T)}");
    var spare = Diagnostic{};
    var own = o;
    own.diag = o.diag ?? &spare;
    errdefer tell(own.diag); // main 带着错误退出时说在哪
    var rows = Rows(T).init(.init(a, text, own));
    defer rows.deinit();
    var out: RawList(T) = .{};
    errdefer {
        for *x in out.items { json.free(T, a, x.*); }
        out.deinit(a);
    }
    while (try rows.take(true)) |x| out.push(a, x);
    return out.to_owned_slice(a);
}

extern fn bs_error_about(text: [*]const u8, n: usize) void;

@cold
fn tell(d: *const Diagnostic) void {
    if (d.line == 0) return;
    var buf: [300]u8 = undefined;
    var spare: [64]u8 = undefined;
    const plain = plain_number(&spare, d.cell()) != d.cell(); // 照给人看的写法读得懂
    const said = fmt.buf_print(
        &buf,
        $"line {d.line}{if (d.column.len != 0) ", column '" else ""}{d.column}{if (d.column.len != 0) "'" else ""}{if (d.len != 0) ": '" else ""}{d.cell()}{if (d.len != 0) "'" else ""}{if (plain) " (numbers written for people are read with '.loose_numbers = true')" else ""}"
    ) catch buf[0..];
    bs_error_about(said.ptr, said.len);
}

/// 一条条读成结构体，不用整份放进内存（r 是 Reader.init 或者 Reader.from_reader 给的，归它放）
@also_called("StreamReader", "Decoder", "DictReader", "Iterator")
pub fn Rows(T: type) type {
    return struct {
        r: Reader,
        where: [#fields(T).len]?usize = undefined, // 每个字段在第几格
        width: usize = 0, // 一行几格；0 是还没看表头

        pub fn init(r: Reader) Self {
            return .{ .r };
        }

        pub fn deinit(self: *Self) void {
            self.r.deinit();
        }

        /// 下一条；没有了是 null。里面的文字到下一次 next 为止有效，要留着的自己抄一份（mem.dupe）
        @until_next_call
        pub fn next(self: *Self) !?T {
            return self.take(false);
        }

        // keep：文字另存一份（从 Reader 的分配器），parse 用
        fn take(self: *Self, comptime keep: bool) !?T {
            if (self.width == 0) (try self.columns()) ?? return null;
            const cells = try self.r.next() ?? return null;
            if (cells.len != self.width) return self.fail("", error.wrong_field_count, "");
            const a = self.r.own.backing;
            var row: T = undefined;
            var done: usize = 0;
            errdefer if (keep) free_first(T, a, &row, done);
            for f, i in #fields(T), [0..) {
                if (self.where[i]) |k| {
                    var buf: [64]u8 = undefined;
                    const cell = if (self.r.o.loose_numbers and comptime is_number(f.type)) plain_number(&buf, cells[k])
                        else cells[k];
                    #field(row, f.name) = value(f.type, a, cell, keep) catch |e| return self.fail(f.name, e, cells[k]);
                } else if (comptime #has_default(T, f.name)) {
                    #field(row, f.name) = if (keep) json.copy(f.type, a, f.default) else f.default;
                } else if (comptime #type_kind(f.type) == .optional) #field(row, f.name) = null;
                done += 1;
            }
            return row;
        }

        // 哪个字段在第几格；一行都没有是 null
        fn columns(self: *Self) !?void {
            for *w, i in &self.where, [0..) { w.* = i; }
            if (!self.r.o.header) {
                self.width = #fields(T).len;
                return .{};
            }
            // 银行、微信、支付宝导出的上面有十几行说明：列名都在的那一行才是表头，往下找 40 行
            var first: Diagnostic = .{};
            for n in [0 as u32 .. 40) {
                const head = try self.r.next() ?? break;
                const missing = self.match(head);
                if (missing.len == 0) {
                    self.width = head.len;
                    return .{};
                }
                if (n == 0) first = .{ .line = self.r.began, .column = missing };
            }
            if (first.column.len == 0) return null; // 一行也没有
            if (self.r.o.diag) |d| d.* = first;
            return error.missing_column;
        }

        // 一行当表头时每个字段在第几格；缺了一定要有的给它的名字
        fn match(self: *Self, head: []const []const u8) []const u8 {
            for f, i in #fields(T), [0..) {
                self.where[i] = head.index_where(|h| => h.trim() == json.outer_name(f.name));
                if (self.where[i] == null and !#has_default(T, f.name) and #type_kind(f.type) != .optional)
                    return json.outer_name(f.name);
            }
            return "";
        }

        fn fail(self: *const Self, column: []const u8, e: anyerror, cell: []const u8) anyerror {
            if (self.r.o.diag) |d| {
                d.* = .{ .line = self.r.began, .column };
                const s = clip(cell, d.buf.len);
                mem.copy(d.buf[0..s.len], s);
                d.len = s.len as u8;
            }
            return e;
        }
    };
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

fn is_number(T: type) bool {
    if (#type_kind(T) == .optional) return is_number(#elem(T));
    return #type_kind(T) in .{ .int, .float, .decimal };
}

const currencies = [_][]const u8{ "¥", "￥", "$", "€", "£", "元", "RMB", "CNY", "USD" };

// 给人看的数变成能读的（见 Options.loose_numbers）；不是这样写的原样给回去，照旧报错
fn plain_number(buf: *[64]u8, cell: []const u8) []const u8 {
    var s = cell.trim();
    var minus = s.starts_with("(") and s.ends_with(")");
    if (minus) s = s[1..^1].trim();
    for _ in [0..2) { // -¥5、¥-5
        if (s.strip_prefix("-")) |x| { if (minus) return cell; minus = true; s = x.trim_start(); }
        for c in currencies { if (s.strip_prefix(c)) |x| { s = x.trim_start(); break; } }
    }
    for c in currencies { if (s.strip_suffix(c)) |x| { s = x.trim_end(); break; } }
    if (s.len == 0 or s.len + 1 > buf.len or !ascii.is_digit(s[0]) and s[0] != '.') return cell;
    const whole = s.before(".");
    var n: usize = 0;
    if (minus) { buf[0] = '-'; n = 1; }
    var group: usize = 0; // 这一组几位
    var grouped = false;
    for c, i in s, [0..) {
        if (i < whole.len and c == ',') {
            if (group == 0 or group > 3 or grouped and group != 3) return cell;
            grouped = true;
            group = 0;
            continue;
        }
        if (i < whole.len) group += 1 else if (i == whole.len and grouped and group != 3) return cell;
        buf[n] = c;
        n += 1;
    }
    if (whole.len == s.len and grouped and group != 3) return cell;
    return buf[0..n];
}

// keep：格子在读行的缓冲里，另存一份
fn value(T: type, a: mem.Allocator, s: []const u8, comptime keep: bool) !T {
    if (comptime T == ?[]const u8 or T == ?[]u8) {
        if (s.len == 0) return null;
        return try value(#elem(T), a, s, keep);
    } else if (comptime #type_kind(T) == .slice) {
        if (comptime #elem(T) != u8) #compile_error($"csv: a cell can't hold a {#type_name(T)}");
        if (comptime !keep and T == []u8)
            #compile_error("csv.Rows lends the text of a cell: make the field a []const u8");
        return if (comptime keep) mem.dupe(a, u8, s) else s;
    } else return fmt.parse_value(T, s);
}

/// 写成 CSV：第一行表头（.header = false 不写），一条一行。要引号的格子才加引号
@also_called("dump", "encode", "to_csv", "serialize")
pub fn write(w: io.Writer, rows: []const $T, o: Options = .{}) !void {
    const end = if (o.crlf) "\r\n" else "\n";
    if (o.header) {
        for f, i in #fields(T), [0..) {
            if (i > 0) (try w.write_byte(o.sep));
            try write_text(w, json.outer_name(f.name), o.sep);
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

/// 写成一整串（从 a 分配），规矩同 write
@also_called("dumps", "to_string", "stringify", "write_all")
pub fn to_text(a: mem.Allocator, rows: []const $T, o: Options = .{}) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    try write(out.writer(), rows, o);
    return out.to_owned_slice();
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

test "表头上面有几行说明（微信、支付宝、银行导出的）：自己往下找；一直没有说头一行缺哪个" {
    const a = testing.allocator();
    const Row = struct { `时间`: []const u8, `金额(元)`: d64, note: ?[]const u8 };
    const bill = "\u{feff}账单明细,,\r\n昵称：[林],,\r\n,,\r\n----列表----,,\r\n时间,金额(元),商品\r\n12-30,18.90,\"咖啡, 大杯\"\r\n12-29,5,地铁\r\n";
    const rows = try parse(Row, a, bill);
    defer free(Row, a, rows);
    try #expect(rows.len == 2 and rows[0].`时间` == "12-30" and rows[0].`金额(元)` == 18.90 and rows[1].note == null);
    var d = Diagnostic{};
    try #expect_error(error.missing_column, parse(Row, a, "a,b\n1,2\n", .{ .diag = &d }));
    try #expect(d.line == 1 and d.column == "时间");
    try #expect((try parse(Row, a, "")).len == 0);
}

test "to_text：整串写出来，读回去一样" {
    const a = testing.allocator();
    const Pet = struct { name: []const u8, age: ?u8 };
    const pets = [_]Pet{ .{ .name = "小 \"黑\", 猫", .age = 3 }, .{ .name = "旺财", .age = null } };
    const text = try to_text(a, pets[0..]);
    defer mem.free(a, text);
    try #expect(text == "name,age\n\"小 \"\"黑\"\", 猫\",3\n旺财,\n");
    const back = try parse(Pet, a, text);
    defer free(Pet, a, back);
    try #expect(back.len == 2 and back[0].name == pets[0].name and back[1].age == null);
}

test "给人看的数：千分位、货币符号、括号的负数，说了才认；分组不对的、说不清的照旧报错，说那格写的什么" {
    const a = testing.allocator();
    const Row = struct { what: []const u8, money: ?d64, n: i64 = 0 };
    const text = "what,money,n\na,\"1,200.50\",\"12,345\"\nb,¥18.90,3\nc,(5.00),-7\nd,- $ 3 ,0\ne,1234567.5 元,1\nf,,1\n";
    const rows = try parse(Row, a, text, .{ .loose_numbers = true });
    defer free(Row, a, rows);
    try #expect(rows[0].money.! == 1200.50 and rows[0].n == 12345 and rows[1].money.! == 18.90);
    try #expect(rows[2].money.! == -5 and rows[2].n == -7 and rows[3].money.! == -3 and rows[4].money.! == 1234567.5);
    try #expect(rows[5].money == null);
    var d = Diagnostic{};
    try #expect_error(error.invalid_number, parse(Row, a, text, .{ .diag = &d })); // 没说就不认
    try #expect(d.line == 2 and d.column == "money" and d.cell() == "1,200.50");
    for bad in [_][]const u8{ "12,34", "1,2345", ",123", "1,,234", "1,234,5", "--5", "1.2,3", "¥", "3 apples" } {
        var buf: [64]u8 = undefined;
        try #expect(plain_number(&buf, bad) == bad or fmt.parse_value(d64, plain_number(&buf, bad)) catch null == null);
    }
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

test "从流里读：一次给几个字节也对，和整段读的一样；行尾到了就给，不等后面的" {
    const a = testing.allocator();
    const text = "\xef\xbb\xbfregion,note,amount,date,units\r\nnorth,x,12.5,2026-01-02,3\r\n\r\n\"south, \"\"east\"\"\nside\",,7,2026-01-03,\r\nw,\"\",1,d,9";
    const all = try parse(Sale, a, text);
    defer free(Sale, a, all);
    for step in [1..9) {
        var from = Drip{ .text, .step };
        var rows = Rows(Sale).init(.from_reader(a, from.reader()));
        defer rows.deinit();
        for *want in all {
            const x = (try rows.next()).!;
            try #expect(x.region == want.region and x.amount == want.amount and x.units == want.units);
        }
        try #expect(try rows.next() == null);
    }
    var slow = Drip{ .text = "a,b\nc,d\n", .step = 4 };
    var r = Reader.from_reader(a, slow.reader());
    defer r.deinit();
    try #expect((try r.next()).![1] == "b" and slow.at == 4);
}

test "从流里读：一条比缓冲长；没收尾的引号、引号后面的字还是错" {
    const a = testing.allocator();
    const long = "x".repeat(a, 200_000);
    defer mem.free(a, long);
    const text = fmt.alloc_print(a, $"1,\"{long}\"\n2,y\n3,\"z");
    defer mem.free(a, text);
    var from = Drip{ .text, .step = 5000 };
    var d: Diagnostic = .{};
    var r = Reader.from_reader(a, from.reader(), .{ .diag = &d });
    defer r.deinit();
    try #expect((try r.next()).![1].len == long.len and (try r.next()).![1] == "y");
    try #expect_error(error.unclosed_quote, r.next());
    try #expect(d.line == 3);
    var odd = Drip{ .text = "\"a\"b\n", .step = 3 };
    var o = Reader.from_reader(a, odd.reader());
    defer o.deinit();
    try #expect_error(error.text_after_quote, o.next());
}

// 一次最多给 step 个字节
test const Drip = struct {
    text: []const u8,
    step: usize,
    at: usize = 0,

    pub fn read(self: *Drip, buf: []u8) !usize {
        const n = #min(#min(self.step, buf.len), self.text.len - self.at);
        mem.copy(buf, self.text[self.at..][0..n]);
        self.at += n;
        return n;
    }

    fn reader(self: *Drip) io.Reader { return self as io.Reader; }
};

test "撞关键字加了 _ 的字段对着没有 _ 的列" {
    const a = testing.allocator();
    const T = struct { type_: u32, name: []const u8 };
    const rows = try parse(T, a, "name,type\nx,3\n");
    defer free(T, a, rows);
    var out = io.BytesWriter.init(a);
    defer out.deinit();
    try write(out.writer(), rows);
    try #expect(rows[0].type_ == 3 and out.data() == "type,name\n3,x\n");
}
