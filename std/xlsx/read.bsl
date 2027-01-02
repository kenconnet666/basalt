//*
读 .xlsx（index.bsl 有例子）：一个 zip，里面几份 XML——workbook.xml 列着有哪些表，sharedStrings.xml 是共用的文字，styles.xml 说哪种
格式是日期，每张表一份 sheetN.xml。表一行行地读（xml.Each），几十万行的也只占一行的内存加上共用的文字。
哪些数算日期、1900 年的那个错照 calamine（MIT）和 ECMA-376 第 18.8.30 节；别人写坏的（没有 r、名字带前缀、路径大小写不对）能认就认。
*//
import std.compress.zip;
import std.core.collections.{List, HashMap};
import std.core.fmt;
import std.core.io;
import std.core.json;
import std.core.decimal;
import std.core.mem;
import std.core.num;
import std.core.text;
import std.core.text.ascii;
import std.core.time.{Date, DateTime, Duration, TimeOfDay};
import std.core.xml;
import .locked.{unlock};

/// 一格
pub const Cell = union(enum) {
    empty,
    text: []const u8,
    number: f64,
    flag: bool,
    time: DateTime, // 日期、日期带几点；表格里没有时区
    span: Duration, // 只有几点几分的（从零点起）、[h]:mm 这种一共多久
    fault: []const u8, // 公式算不出来："#N/A"、"#DIV/0!"

    /// 看到的字：数照最短的写法，日期是 2026-12-31（不在零点的带上几点）
    pub fn format(self: Cell, w: io.Writer) !void {
        switch (self) {
            .empty => {},
            .text, .fault => |s| try w.write(s),
            .number => |x| try write_number(w, x),
            .flag => |x| try w.write(if (x) "TRUE" else "FALSE"),
            .time => |t| {
                try w.print($"{t.date()}");
                if (t.hour != 0 or t.minute != 0 or t.second != 0)
                    try w.print($" {t.hour:02}:{t.minute:02}:{t.second:02}");
            },
            .span => |d| try write_span(w, d),
        }
    }

    @also_called("to_string", "str")
    pub fn to_text(self: Cell, a: mem.Allocator) []const u8 { return fmt.alloc_print(a, $"{self}"); }
};

fn write_number(w: io.Writer, x: f64) !void {
    if (#abs(x) < 1e15 and x == #trunc(x)) try w.print($"{x as i64}") else try w.print($"{x}");
}

fn write_span(w: io.Writer, d: Duration) !void {
    const s = (d.ns + 500_000_000) / 1_000_000_000;
    try w.print($"{s / 3600:02}:{s / 60 % 60:02}:{s % 60:02}");
}

/// 读成结构体时错在哪一格。直接打：$"{d}" 是 "D7 (price): '¥3' isn't a d128"
pub const Diagnostic = struct {
    row: u32 = 0, // 从 1 数，同表格里看到的
    column: []const u8 = "", // 列名（字段的名字）
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 { return self.buf[0..self.len]; }

    pub fn format(self: *const Diagnostic, w: io.Writer) !void { return w.write(self.message()); }

    fn set(self: *Diagnostic, row: u32, column: []const u8, s: fmt.Interp) void {
        self.row = row;
        self.column = column;
        var w = io.FixedWriter.init(&self.buf);
        w.writer().print(s) catch {}; // 太长的截断
        self.len = text.first_invalid(w.written()) ?? w.written().len; // 半个字去掉
    }
};

pub const ReadOptions = struct {
    limit: usize = 1 << 30, // 里面一份解开以后最多多大：几 KB 的压缩包能解出几百 GB
    password: ?[]const u8 = null, // 打开密码
};

pub const ParseOptions = struct {
    sheet: []const u8 = "", // xlsx.parse 用：叫什么的那张；不写是头一张看得见的
    header: ?u32 = null, // 列名在第几行（从 1 数）；不写的自己找：头 40 行里列名都在的那一行（上面常有大标题）
    diag: ?*Diagnostic = null,
    password: ?[]const u8 = null, // 打开密码
};

extern fn bs_error_about(text: [*]const u8, n: usize) void;

/// 一整份读成结构体：头一张看得见的表（.sheet 点名），列照名字对。同 csv.parse
@also_called("load", "read", "decode", "from_xlsx", "deserialize")
pub fn parse(T: type, @arena a: mem.Allocator, bytes: []const u8, o: ParseOptions = .{}) ![]T {
    const book = try open(a, bytes, .{ .password = o.password });
    const s = if (o.sheet.len != 0) book.sheet(o.sheet) ?? return error.no_such_sheet
        else for_eyes(book.sheets) ?? return error.no_such_sheet;
    return s.parse(T, a, o);
}

fn for_eyes(all: []const Sheet) ?*const Sheet {
    for *s in all { if (!s.hidden) return s; }
    return null;
}

/// 打开一份（只读目录、表的名字、共用的文字）。加了打开密码的给 .password：没给是 error.needs_password，
/// 不对是 error.wrong_password。.xls（2003 以前的）是 error.old_format，别的文件是 error.not_xlsx
@also_called("load", "read", "from_bytes")
pub fn open(@arena a: mem.Allocator, bytes: []const u8, o: ReadOptions = .{}) !*Book {
    const ar = zip.Archive.open(
        a, if (bytes.starts_with("\xd0\xcf\x11\xe0")) try unlock(a, bytes, o.password) else bytes
    ) catch return error.not_xlsx;
    const b = mem.new(a, Book{ .a, .zip = ar, .limit = o.limit });
    const main = b.target_of("_rels/.rels", "", "/officeDocument") ?? "xl/workbook.xml";
    const doc = try b.xml_part(main) ?? return error.not_xlsx;
    if (doc.local_name() != "workbook") return error.not_xlsx;
    const dir = main[0 .. (main.last_index_of("/") ?? 0)];
    const rels = fmt.alloc_print(a, $"{dir}/_rels/{main[dir.len..].trim_start("/")}.rels").trim_start("/");
    const links = try b.xml_part(rels);
    var all = List(Sheet).init(a);
    for x in doc.all() {
        const n = x.local_name();
        if (n == "workbookPr" and x.parent == doc) b.from_1904 = (x.attr("date1904") ?? "") in .{ "1", "true" };
        if (n != "sheet") continue;
        const id = for_id(x) ?? continue;
        const to = if (links) |l| target(a, l, dir, id, "") ?? continue else continue;
        all.push(.{
            .book = b,
            .name = x.attr("name") ?? "",
            .hidden = (x.attr("state") ?? "visible") != "visible",
            .path = to
        });
    }
    b.sheets = all.items;
    b.looks = b.read_looks(b.target_of(rels, dir, "/styles")) catch |e| if (e == error.bad_xml) &.{} else return e;
    if (b.target_of(rels, dir, "/sharedStrings")) |at| b.words = try b.read_words(at);
    return b;
}

// r:id，前缀可能是别的
fn for_id(x: *const xml.Node) ?[]const u8 {
    for t in x.attrs { if (t.name.ends_with(":id")) return t.value; }
    return null;
}

// 关系表里那一条指着哪一份：按 id，或者按种类的结尾
fn target(a: mem.Allocator, rels: *const xml.Node, dir: []const u8, id: []const u8, kind: []const u8) ?[]const u8 {
    for r in rels.children() {
        if (if (id.len != 0) (r.attr("Id") ?? "") != id else !(r.attr("Type") ?? "").ends_with(kind)) continue;
        const to = (r.attr("Target") ?? continue).replace(a, "\\", "/");
        if (to.starts_with("/")) return to[1..];
        if (dir.len == 0) return to;
        return fmt.alloc_print(a, $"{dir}/{to.strip_prefix("./") ?? to}");
    }
    return null;
}

/// 一份工作簿。内存都在 open 给的区里
pub const Book = struct {
    @arena a: mem.Allocator,
    sheets: []const Sheet = &.{}, // 照标签的先后；图表单独占一张的不在里面读不出格子
    from_1904: bool = false, // 老的 Mac 版：日期从 1904 年数起
    zip: zip.Archive,
    limit: usize,
    words: []const []const u8 = &.{}, // 共用的文字
    looks: []const Look = &.{}, // 第几种样式的数是什么

    /// 叫 name 的表；没有是 null
    @also_called("get_sheet", "worksheet", "sheet_by_name")
    pub fn sheet(self: *const Book, name: []const u8) ?*const Sheet {
        for *s in self.sheets { if (s.name == name) return s; }
        return null;
    }

    // 里面的一份，解开；没有是 null。路径的大小写常和目录里的对不上
    fn part(self: *const Book, path: []const u8) !?[]const u8 {
        const m = self.zip.find(path) ?? {
            const i = self.zip.items.index_where(|x| => same_path(x.path, path)) ?? return null;
            return try self.unpack(&self.zip.items[i]);
        };
        return try self.unpack(m);
    }

    fn unpack(self: *const Book, m: *const zip.Member) ![]const u8 {
        if (m.size > self.limit) return error.too_big;
        return self.zip.read(self.a, m);
    }

    fn xml_part(self: *const Book, path: []const u8) !?*xml.Node {
        const s = try self.part(path) ?? return null;
        return try xml.parse(self.a, s, .{});
    }

    fn target_of(self: *const Book, rels: []const u8, dir: []const u8, kind: []const u8) ?[]const u8 {
        const doc = (self.xml_part(rels) catch return null) ?? return null;
        return target(self.a, doc, dir, "", kind);
    }

    fn read_words(self: *const Book, path: []const u8) ![]const []const u8 {
        const s = try self.part(path) ?? return &.{};
        var out = List([]const u8).init(self.a);
        var it = xml.Each.init(self.a, s, prefixed(self.a, s, "si"));
        defer it.deinit();
        while (try it.next()) |x| out.push(words_in(self.a, x));
        return out.items;
    }

    fn read_looks(self: *const Book, path: ?[]const u8) ![]const Look {
        const doc = try self.xml_part(path ?? return &.{}) ?? return &.{};
        const Own = struct { id: u32, look: Look };
        var own = List(Own).init(self.a);
        var out = List(Look).init(self.a);
        for x in doc.all() {
            const n = x.local_name();
            if (n == "numFmt") {
                const id = fmt.parse_int(u32, x.attr("numFmtId") ?? "") catch continue;
                own.push(.{ .id, .look = look_of(x.attr("formatCode") ?? "") });
            } else if (n == "xf" and x.parent.!.local_name() == "cellXfs") {
                const id = fmt.parse_int(u32, x.attr("numFmtId") ?? "0") catch 0;
                const i = own.items.index_where(|f| => f.id == id);
                out.push(if (i) |k| own.items[k].look else usual_look(id));
            }
        }
        return out.items;
    }
};

// 不分大小写，\ 和 / 一样
fn same_path(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    for c, d in x, y { if (ascii.to_lower(if (c == '\\') '/' else c) != ascii.to_lower(d)) return false; }
    return true;
}

// <si>、<is> 里的字：一整段，或者几段不同样子的；注音（rPh）不算。里面的 _x000D_ 是写不进 XML 的字
fn words_in(@arena a: mem.Allocator, x: *const xml.Node) []const u8 {
    var one: []const u8 = "";
    var many = List(u8).init(a);
    for k in x.children() {
        const t = switch (k.local_name()) {
            "t" => k,
            "r" => named(k, "t") ?? continue,
            else => continue,
        };
        // 两头的空白没写 xml:space="preserve" 的 Excel 会去掉
        const said = if ((t.attr("xml:space") ?? "") == "preserve") t.text else t.text.trim();
        if (one.len == 0 and many.items.len == 0) { one = said; continue; }
        if (many.items.len == 0) many.append_slice(one);
        many.append_slice(said);
    }
    const s = if (many.items.len != 0) many.items else mem.dupe(a, u8, one);
    return if (s.contains("_x")) unescaped(a, s) else s;
}

fn unescaped(@arena a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init(a);
    var i: usize = 0;
    while (i < s.len) {
        const r = s[i..];
        if (r.len >= 7 and r[0] == '_' and r[1] == 'x' and r[6] == '_' and r[2..6].all(ascii.is_hex)) {
            const c = fmt.parse_int(u32, r[2..6], 16) catch 0;
            if (c < 0xd800 or c > 0xdfff) {
                var four: [4]u8 = undefined;
                out.append_slice(four[0..text.encode(c, &four)]);
                i += 7;
                continue;
            }
        }
        out.push(s[i]);
        i += 1;
    }
    return out.items;
}

fn named(x: *const xml.Node, name: []const u8) ?*xml.Node {
    for k in x.children() { if (k.local_name() == name) return k; }
    return null;
}

// 这一份里它写成什么样：有的带前缀（.NET 的库写的 <x:row>），看头一个
fn prefixed(@arena a: mem.Allocator, s: []const u8, name: []const u8) []const u8 {
    var i: usize = 0;
    while (s[i..].index_of_byte('<')) |k| {
        i += k + 1;
        const word = s[i..][0 .. s[i..].index_of_any(" />\t\r\n") ?? s.len - i];
        const tail = word.strip_suffix(name) ?? continue;
        if (tail.len == 0 or (tail[^1] == ':' and tail[0] != '/')) return mem.dupe(a, u8, word);
    }
    return name;
}

// ---------------------------------------------------------------- 哪些数是日期

const Look = enum { number, time, span }; // span：[h]:mm，超过一天也接着数的；别的带年月日时分的都是 time，不满一天的数算几点几分

// 自带的格式（ECMA-376 第 18.8.30 节；27～36、50～58 是东亚的）
fn usual_look(id: u32) Look {
    return switch (id) {
        in [14..22], in [27..36], 45, 47, in [50..58] => .time,
        46 => .span,
        else => .number,
    };
}

// 自己写的格式：引号、反斜杠后面、方括号里（[h] 除外）的不是格式
fn look_of(code: []const u8) Look {
    var found = false;
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        switch (code[i]) {
            '"' => i += 1 + (code[i + 1 ..].index_of_byte('"') ?? return .number),
            '\\', '_', '*' => i += 1,
            ';' => break, // 后面是负数、零的
            '[' => {
                const n = code[i..].index_of_byte(']') ?? return .number;
                if (n > 1 and code[i + 1 .. i + n].all(|c| => c | 0x20 in .{ 'h', 'm', 's' })) return .span;
                i += n;
            },
            'y', 'Y', 'm', 'M', 'd', 'D', 'h', 'H', 's', 'S' => found = true,
            'a', 'A' => {
                if (begins(code[i..], "am/pm")) i += 4
                else if (begins(code[i..], "a/p")) i += 2;
            },
            'g', 'G' => if (begins(code[i..], "general")) return .number,
            else => {},
        }
    }
    return if (found) .time else .number;
}

fn begins(s: []const u8, word: []const u8) bool {
    return s.len >= word.len and ascii.eql_ignore_case(s[0..word.len], word);
}

test "格式：哪些是日期、哪些是一段时间" {
    for s in [_][]const u8{
        "yyyy-mm-dd", "m/d/yy h:mm", "yyyy\"年\"m\"月\"d\"日\";@", "mmm-yy", "mm", "h:mm:ss AM/PM", "mm:ss.0"
    } {
        try #expect(look_of(s) == .time);
    }
    for s in [_][]const u8{ "[h]:mm:ss", "[mm]" } { try #expect(look_of(s) == .span); }
    for s in [_][]const u8{
        "General", "0.00", "[Red]#,##0.00", "#,##0.00\\ \"day\"", "0.00E+00", "_-* #,##0_-", "@", "\"d", "["
    } {
        try #expect(look_of(s) == .number);
    }
}

// 从 1899-12-30（1904-01-01）起的天数。1900 年的那一套把 1900 当闰年，2 月 29 日以前的差一天
fn when(days: f64, from_1904: bool) ?DateTime {
    if (!(days >= 0 and days < 2_958_466)) return null; // 到 9999-12-31
    const whole = if (from_1904) days + 1462 else if (days < 60) days + 1 else days;
    return DateTime.from_unix_ms(#round((whole - 25569) * 86_400_000) as i64);
}

// ---------------------------------------------------------------- 一张表

const most_rows: u32 = 1 << 20;
const most_columns: u32 = 1 << 14;
const most_cells: usize = 1 << 26; // 整张读时连空着的一共多少格：每行只写最右边一格的，几 MB 能占几十 GB

/// 还没变成值的一格
const Raw = struct {
    column: u32,
    kind: enum { number, text, flag, fault, iso },
    text: []const u8,
    look: Look = .number,
    kept: bool = false
}; // kept：共用的文字，跟着工作簿一直在

pub const Sheet = struct {
    book: *const Book,
    name: []const u8,
    hidden: bool = false,
    path: []const u8,

    /// 整张读成一行行的格子：第 i 个就是第 i+1 行，中间空着的行是空的；末尾空着的格子、行不在里面
    @also_called("cells", "values", "read_all", "to_rows", "iter_rows", "get_all_values")
    pub fn rows(self: *const Sheet, @arena a: mem.Allocator) ![]const []const Cell {
        var out = List([]const Cell).init(a);
        var total: usize = 0;
        var it = try self.reader(a);
        defer it.deinit();
        while (try it.step()) {
            total += it.raws.items[^1].column + 1;
            if (total > most_cells) return error.too_big;
            while (out.items.len + 1 < it.row) out.push(&.{});
            for *x in it.raws.items { if (!x.kept) x.* = .{ ..x.*, .text = mem.dupe(a, u8, x.text), .kept = true }; }
            out.push(mem.dupe(a, Cell, it.line()));
        }
        return out.items;
    }

    /// 哪些格子是公式、原文是什么（不带开头的等号），照先后。值还在 rows 里：rows[f.row][f.column]。
    /// 往下拖出来的一串公式，文件里只写头一个的原文，这里给的是各自挪好的
    @also_called("worksheet_formula", "get_formulas", "iter_formulas")
    pub fn formulas(self: *const Sheet, @arena a: mem.Allocator) ![]const FormulaAt {
        const s = try self.book.part(self.path) ?? return error.no_such_sheet;
        var out = List(FormulaAt).init(a);
        var shared: HashMap([]const u8, FormulaAt) = .{}; // 号 → 头一个
        var it = xml.Each.init(a, s, prefixed(self.book.a, s, "row"), .{}, null);
        defer it.deinit();
        var row: u32 = 0;
        while (try it.next()) |x| {
            row = fmt.parse_int(u32, x.attr("r") ?? "") catch row + 1;
            if (row == 0 or row > most_rows) return error.bad_xlsx;
            var column: u32 = 0;
            for c in x.children() {
                if (c.local_name() != "c") continue;
                if (c.attr("r")) |at| if (read_place(at)) |p| if (p.column >= column) { column = p.column; };
                if (column >= most_columns) return error.bad_xlsx;
                defer column += 1;
                const f = named(c, "f") ?? continue;
                var here = FormulaAt{ .row = row - 1, .column, .text = f.text };
                const group = if (f.attr("t") == "shared") f.attr("si") else null;
                if (f.text.len == 0) {
                    const first = shared.get(group ?? continue) ?? continue;
                    here.text = moved(
                        a, first.text, row as i64 - 1 - first.row as i64, column as i64 - first.column as i64
                    );
                } else {
                    here.text = mem.dupe(a, u8, f.text);
                    if (group) |g| shared.put(a, mem.dupe(a, u8, g), here);
                }
                out.push(here);
            }
        }
        return out.items;
    }

    /// 一行行地读：几十万行的不用整张放进内存。空着的行跳过，在第几行看 it.row
    pub fn reader(self: *const Sheet, a: mem.Allocator) !Rows {
        const s = try self.book.part(self.path) ?? return error.no_such_sheet;
        return .{
            .book = self.book,
            .it = .init(a, s, prefixed(self.book.a, s, "row"), .{}, null),
            .raws = .init(a),
            .cells = .init(a)
        };
    }

    /// 读成结构体，列照名字对（没有的列用默认值，?T 是 null），空着的行跳过
    pub fn parse(self: *const Sheet, T: type, @arena a: mem.Allocator, o: ParseOptions = .{}) ![]T {
        if (comptime #type_kind(T) != .struct_)
            #compile_error($"xlsx.parse reads rows into a struct whose fields are the columns, not {#type_name(T)}");
        var spare = Diagnostic{};
        const d = o.diag ?? &spare;
        d.* = .{};
        return self.parse_into(T, a, o.header, d) catch |e| {
            if (d.len != 0) bs_error_about(&d.buf, d.len);
            return e;
        };
    }

    fn parse_into(self: *const Sheet, T: type, @arena a: mem.Allocator, header: ?u32, d: *Diagnostic) ![]T {
        var it = try self.reader(a);
        defer it.deinit();
        var where: [#fields(T).len]?u32 = undefined;
        var seen: u32 = 0;
        var best: usize = 0;
        while (true) { // 找列名那一行
            if (!try it.step()) return if (seen == 0) &.{} else error.missing_column;
            if (header) |h| if (it.row < h) continue;
            seen += 1;
            const got = columns(T, it.raws.items, &where);
            if (got.missing.len == 0) break;
            if (d.len == 0 or got.found > best) { // 说最像列名的那一行缺哪个
                best = got.found;
                d.set(it.row, got.missing, $"no column is named '{got.missing}' in row {it.row}");
            }
            if (header != null or seen == 40) return error.missing_column;
        }
        d.* = .{};
        var out = List(T).init(a);
        while (try it.step()) {
            var row: T = undefined;
            for f, i in #fields(T), [0..) {
                const raw = if (where[i]) |k| cell_at(it.raws.items, k) else null;
                #field(row, f.name) = if (raw) |r| self.value(f.type, a, &it, &r) catch |e| {
                    d.set(
                        it.row, f.name,
                        $"{place(r.column)}{it.row} ({json.outer_name(f.name)}): '{r.text}' isn't {wanted(f.type)}"
                    );
                    return e;
                } else if (comptime #has_default(T, f.name)) f.default
                    else if (comptime #type_kind(f.type) == .optional) null
                    else if (comptime f.type == []const u8) ""
                    else {
                        d.set(it.row, f.name, $"{place(where[i].!)}{it.row} ({json.outer_name(f.name)}) is empty");
                        return error.empty_cell;
                    };
            }
            out.push(row);
        }
        return out.items;
    }

    fn value(self: *const Sheet, V: type, @arena a: mem.Allocator, it: *const Rows, r: *const Raw) !V {
        if (comptime #type_kind(V) == .optional) return try self.value(#elem(V), a, it, r)
        else if (comptime V == []const u8) {
            if (r.kind == .text) return if (r.kept) r.text else mem.dupe(a, u8, r.text);
            if (r.kind == .number and r.look == .number and r.text.len <= 15 and r.text.all(ascii.is_digit))
                return mem.dupe(a, u8, r.text);
            return it.cell(r).to_text(a);
        }
        const s = r.text.trim();
        if (r.kind == .fault) return error.fault_in_cell;
        if (r.kind != .number) return convert(V, s);
        if (comptime V == DateTime or V == Date) {
            const t = when(try fmt.parse_float(f64, s), self.book.from_1904) ?? return error.bad_date;
            return if (V == Date) t.date() else t;
        } else if (comptime V == Duration or V == TimeOfDay) {
            const days = try fmt.parse_float(f64, s);
            if (!(days >= 0 and days < 1e6)) return error.bad_time;
            const d = Duration.from_ms(#round(days * 86_400_000) as u64);
            if (V == Duration) return d
            else {
                const ms = (d.ns / 1_000_000) % 86_400_000; // 带日期的只要几点
                return .{
                    .hour = (ms / 3_600_000) as u8,
                    .minute = (ms / 60_000 % 60) as u8,
                    .second = (ms / 1000 % 60) as u8,
                    .nanos = (ms % 1000 * 1_000_000) as u32
                };
            }
        } else if (comptime #type_kind(V) == .int) {
            return fmt.parse_int(V, s) catch {
                const x = try fmt.parse_float(f64, s); // 3.0、1E3、公式算出来的 2.9999999999999996
                const n = #round(x);
                if (#abs(x - n) > 1e-9 * #max(1.0, #abs(x)) or #abs(n) > 9_007_199_254_740_992) return error.not_whole;
                return num.checked_cast(n as i64, V) ?? return error.overflow;
            };
        } else if (comptime decimal.is_decimal(V)) return decimal_of(V, s)
        else if (comptime V == bool) return try fmt.parse_float(f64, s) != 0
        else return convert(V, s);
    }
};

// 文字的格子、别的类型：同 csv、表单
fn convert(V: type, s: []const u8) !V { return fmt.parse_value(V, s); }

// 表格里的数都是 f64：12.3 存成 12.300000000000001 的，照它显示的 15 位有效数字取
fn decimal_of(V: type, s: []const u8) !V {
    const x = try fmt.parse_decimal(V, s);
    var digits: i32 = 0; // 有效数字
    for c in s.before("E").before("e") { if (ascii.is_digit(c) and (digits != 0 or c != '0')) digits += 1; }
    if (digits <= 15) return x;
    const top = #abs(try fmt.parse_float(f64, s));
    const whole: i32 = if (top == 0) 1 else #floor(#log10(top)) as i32 + 1;
    return decimal.normalize(decimal.round_to(x, 15 - whole));
}

fn wanted(T: type) []const u8 {
    return comptime switch (#type_kind(T)) {
        .optional => wanted(#elem(T)),
        .int => $"a whole number ({#type_name(T)})",
        .bool => "yes or no",
        else => if (T == Date or T == DateTime) "a date" else if (T == TimeOfDay or T == Duration) "a time"
            else $"a {#type_name(T)}",
    };
}

// 每个字段在第几列；对上了几个，缺了一定要有的是哪个（空的：不缺）
fn columns(T: type, head: []const Raw, where: *[#fields(T).len]?u32) struct { found: usize, missing: []const u8 } {
    var found: usize = 0;
    var missing: []const u8 = "";
    for f, i in #fields(T), [0..) {
        where[i] = null;
        for *r in head {
            if (r.kind != .text or r.text.trim() != json.outer_name(f.name)) continue;
            where[i] = r.column;
            break;
        }
        if (where[i] != null) found += 1
        else if (missing.len == 0 and !#has_default(T, f.name) and #type_kind(f.type) != .optional)
            missing = json.outer_name(f.name);
    }
    return .{ .found, .missing };
}

fn cell_at(raws: []const Raw, column: u32) ?Raw {
    for r in raws { if (r.column == column) return r; }
    return null;
}

/// 第几列的字母：0 是 A，26 是 AA。放进插值里：$"{xlsx.place(3)}7" 是 D7
pub fn place(column: u32) Place { return .{ .column }; }

pub const Place = struct {
    column: u32,

    pub fn format(self: Place, w: io.Writer) !void {
        var buf: [8]u8 = undefined;
        var n: usize = buf.len;
        var k = self.column + 1;
        while (k != 0) : (k = (k - 1) / 26) { n -= 1; buf[n] = 'A' + ((k - 1) % 26) as u8; }
        try w.write(buf[n..]);
    }
};

/// 一格公式：Sheet.formulas 给的。row、column 从 0 数，就是 rows 的下标；印成字是 "D7: SUM(D2:D6)"
pub const FormulaAt = struct {
    row: u32,
    column: u32,
    text: []const u8,

    pub fn format(self: FormulaAt, w: io.Writer) !void {
        return w.print($"{place(self.column)}{self.row + 1}: {self.text}");
    }
};

// 公式从一格抄到另一格：没用 $ 钉住的跟着挪。字、别的表的名字、方括号里的、函数名不动；挪出了表的是 #REF!
fn moved(a: mem.Allocator, s: []const u8, down: i64, right: i64) []const u8 {
    var out = List(u8).init(a);
    defer out.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c in "\"'") { // 引号里的写两个是它自己：当挨着的两段，一样原样抄
            const end = if (s[i + 1 ..].index_of(s[i..][0..1])) |n| i + n + 2 else s.len;
            out.append_slice(s[i..end]);
            i = end;
            continue;
        }
        if (c == '[') {
            var deep: usize = 0;
            const start = i;
            while (i < s.len) : (i += 1) {
                if (s[i] == '[') deep += 1;
                if (s[i] == ']') { deep -= 1; if (deep == 0) { i += 1; break; } }
            }
            out.append_slice(s[start..i]);
            continue;
        }
        if (!in_word(c)) { out.push(c); i += 1; continue; }
        const start = i;
        while (i < s.len and in_word(s[i])) : (i += 1) {}
        const after: u8 = if (i < s.len) s[i] else 0;
        const before: u8 = if (start > 0) s[start - 1] else 0;
        const spot = if (after in "(![") null else Spot.parse(s[start..i]);
        if (spot) |p| if (p.whole() or before == ':' or after == ':') { p.write(&out, down, right); continue; };
        out.append_slice(s[start..i]);
    }
    return out.to_owned_slice();
}

fn in_word(c: u8) bool { return ascii.is_alnum(c) or c in "$._\\" or c >= 0x80; }

// 公式里写的一处：A1、$B$2，或者整列 A、整行 3（A:C、3:5 的一头）
const Spot = struct {
    column: ?u32 = null,
    row: ?u32 = null,
    column_fixed: bool = false,
    row_fixed: bool = false,

    fn whole(self: Spot) bool { return self.column != null and self.row != null; }

    fn parse(s: []const u8) ?Spot {
        var p = Spot{};
        var i: usize = 0;
        if (s[0] == '$') { p.column_fixed = true; i = 1; }
        const letters = i;
        var c: u32 = 0;
        while (i < s.len and ascii.is_alpha(s[i])) : (i += 1) c = c *| 26 +| ((s[i] | 0x20) - 'a' + 1);
        if (i > letters) {
            if (c > most_columns) return null;
            p.column = c - 1;
            if (i < s.len and s[i] == '$') { p.row_fixed = true; i += 1; }
        } else {
            p.row_fixed = p.column_fixed;
            p.column_fixed = false;
        }
        if (i == s.len) return if (p.column == null or p.row_fixed) null else p;
        if (!s[i..].all(|x| => ascii.is_digit(x))) return null;
        const row = fmt.parse_int(u32, s[i..]) catch return null;
        if (row == 0 or row > most_rows) return null;
        p.row = row - 1;
        return p;
    }

    fn write(self: Spot, out: *List(u8), down: i64, right: i64) void {
        const c = if (self.column) |x| x as i64 + (if (self.column_fixed) 0 else right) else 0;
        const r = if (self.row) |x| x as i64 + (if (self.row_fixed) 0 else down) else 0;
        if (c not in [0 .. most_columns as i64) or r not in [0 .. most_rows as i64)) {
            out.append_slice("#REF!");
            return;
        }
        if (self.column_fixed) out.push('$');
        if (self.column != null) out.print($"{place(c as u32)}");
        if (self.row_fixed) out.push('$');
        if (self.row != null) out.print($"{r + 1}");
    }
};

// "BC23" 的列、行；写得不对是 null
fn read_place(s: []const u8) ?struct { column: u32, row: u32 } {
    var c: u32 = 0;
    var i: usize = 0;
    while (i < s.len and ascii.is_alpha(s[i])) : (i += 1) c = c *| 26 +| ((s[i] | 0x20) - 'a' + 1);
    const row = fmt.parse_int(u32, s[i..]) catch return null;
    return if (c == 0 or c > most_columns or row == 0 or row > most_rows) null else .{ .column = c - 1, .row };
}

/// Sheet.reader 给的
pub const Rows = struct {
    book: *const Book,
    row: u32 = 0, // 刚读的是第几行，从 1 数
    it: xml.Each,
    raws: List(Raw),
    cells: List(Cell),

    @arena
    pub fn deinit(self: *Rows) void {
        self.it.deinit();
        self.raws.deinit();
        self.cells.deinit();
    }

    /// 下一行有东西的，末尾空着的不在里面；没有了是 null。格子到下一次 next 为止有效
    @until_next_call
    pub fn next(self: *Rows) !?[]const Cell {
        return if (try self.step()) self.line() else null;
    }

    // 读好的那一行变成一格格的，中间空着的补上
    fn line(self: *Rows) []const Cell {
        self.cells.clear();
        for *r in self.raws.items {
            while (self.cells.items.len < r.column) self.cells.push(.empty);
            self.cells.push(self.cell(r));
        }
        return self.cells.items;
    }

    // 读一行进 raws：只有有东西的格子，照列的先后
    fn step(self: *Rows) !bool {
        while (try self.it.next()) |x| {
            const said = fmt.parse_int(u32, x.attr("r") ?? "") catch self.row + 1;
            if (said <= self.row or said > most_rows) return error.bad_xlsx;
            self.row = said;
            self.raws.clear();
            var column: u32 = 0;
            for c in x.children() {
                if (c.local_name() != "c") continue;
                if (c.attr("r")) |at| if (read_place(at)) |p| if (p.column >= column) { column = p.column; };
                if (column >= most_columns) return error.bad_xlsx;
                if (self.raw(c, column)) |r| self.raws.push(r);
                column += 1;
            }
            if (self.raws.items.len != 0) return true;
        }
        return false;
    }

    fn raw(self: *Rows, c: *const xml.Node, column: u32) ?Raw {
        const kind = c.attr("t") ?? "n";
        if (kind == "inlineStr") {
            const s = words_in(self.it.one(), named(c, "is") ?? return null);
            return if (s.len == 0) null else .{ .column, .kind = .text, .text = s };
        }
        const v = (named(c, "v") ?? return null).text;
        if (v.len == 0) return null;
        switch (kind) {
            "s" => {
                const i = fmt.parse_int(usize, v.trim()) catch return null;
                if (i >= self.book.words.len or self.book.words[i].len == 0) return null;
                return .{ .column, .kind = .text, .text = self.book.words[i], .kept = true };
            },
            "str" => return .{
                .column,
                .kind = .text,
                .text = if (v.contains("_x")) unescaped(self.it.one(), v) else v
            },
            "b" => return .{ .column, .kind = .flag, .text = if (v.trim() == "0") "false" else "true" },
            "e" => return .{ .column, .kind = .fault, .text = v },
            "d" => return .{ .column, .kind = .iso, .text = v },
            else => {},
        }
        const style = fmt.parse_int(usize, c.attr("s") ?? "0") catch 0;
        return .{
            .column,
            .kind = .number,
            .text = v.trim(),
            .look = if (style < self.book.looks.len) self.book.looks[style] else .number
        };
    }

    fn cell(self: *const Rows, r: *const Raw) Cell {
        switch (r.kind) {
            .text => return .{ .text = r.text },
            .flag => return .{ .flag = r.text == "true" },
            .fault => return .{ .fault = r.text },
            .iso => {
                if (DateTime.parse(r.text)) |t| return .{ .time = t } else |_| {}
                if (Date.parse(r.text)) |d| return .{ .time = d.at() } else |_| {}
                const t = TimeOfDay.parse(r.text) catch return .{ .text = r.text };
                return .{ .span = .from_ns(((t.hour as u64 * 60
                    + t.minute) * 60 + t.second) * 1_000_000_000 + t.nanos) };
            },
            .number => {},
        }
        const x = fmt.parse_float(f64, r.text) catch return .{ .text = r.text };
        if (r.look == .time and x >= 1) { if (when(x, self.book.from_1904)) |t| return .{ .time = t }; }
        if (r.look != .number and x >= 0 and x < 1e6) return .{ .span = .from_ms(#round(x * 86_400_000) as u64) };
        return .{ .number = x };
    }
};
