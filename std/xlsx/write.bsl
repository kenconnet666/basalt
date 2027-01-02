//*
写 .xlsx：一张表一张表、一行一行地写，边写边压边出（zip.Writer）。文字直接写在格子里（inlineStr），不攒共用的那一份；
样式用到一种记一种，最后写。各份 XML 该有什么照 rust_xlsxwriter（MIT）写出来的。
*//
import std.compress.zip;
import std.core.collections.{List};
import std.core.fmt;
import std.core.io;
import std.core.json;
import std.core.decimal;
import std.core.mem;
import std.core.text;
import std.core.time.{Date, DateTime, Duration, TimeOfDay};
import .read.{Cell, place};

/// 一格什么样子。颜色是 0xrrggbb；format 是 Excel 的数字格式："0.0%"、"¥#,##0.00"、"yyyy年m月d日"，空的照类型来
@derive(.eq)
@also_called("Style", "Format", "CellStyle", "CellFormat")
pub const Look = struct {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    size: f64 = 0, // 字多大（磅）；0 是平常的 11
    color: ?u32 = null, // 字的颜色
    fill: ?u32 = null, // 底色
    border: Border = .none, // 四边的线
    align: Align = .auto, // 横着靠哪；auto 是数靠右、字靠左
    middle: bool = false, // 竖着居中（平常靠下）：合并了几行的用
    wrap: bool = false, // 太长的在格子里折行；字里有换行的也要它才分得开
    format: []const u8 = "",

    pub const Border = enum { none, thin, medium };
    pub const Align = enum { auto, left, center, right };

    // 写了的盖住 base 的
    fn over(self: Look, base: Look) Look {
        var out = base;
        for f in #fields(Look) {
            if (!same(#field(self, f.name), f.default)) #field(out, f.name) = #field(self, f.name);
        }
        return out;
    }

    fn same(a: $T, b: T) bool { return if (comptime T == []const u8) a.len == b.len else a == b; }
};

/// 写在字段上：@xlsx.Column(.{ .format = "0.0%", .width = 10 }) rate: f64。width 是几个字符宽，0 是照内容；look 是这一列的样子
pub const Column = struct { format: []const u8 = "", width: f64 = 0, look: Look = .{} };

/// 公式，不写开头的等号：xlsx.Formula{ .text = "SUM(C2:C48)" }。Excel 打开时会算；不会算的程序（读数据的脚本、预览）看的是 value，
/// 自己算好了就给上：.{ .text = "SUM(C2:C48)", .value = .{ .number = total } }，不给它们读到的是空着
pub const Formula = struct { text: []const u8, value: Cell = .empty };

/// 点得开的链接：xlsx.Link{ .text = "订单 1024", .url = "https://…" }。网址最长 255 个字（Excel 的公式里只放得下这么多），更长的只剩字
@also_called("Hyperlink", "Url")
pub const Link = struct { text: []const u8, url: []const u8 };

/// 这一格自己的样子，盖在 row 的 look 上面：s.row(.{ "合计", xlsx.styled(total, .{ .color = 0xc00000 }) })
@also_called("with_style", "with_look", "cell", "format_cell")
pub fn styled(value: $T, look: Look) Styled(T) { return .{ .value, .look }; }

pub const Styled(T: type) = struct {
    value: T,
    look: Look = .{},

    const own_look = true;
};

pub const SheetOptions = struct {
    header: bool = true, // rows 写不写列名那一行
    widths: []const f64 = &.{}, // 各列几个字符宽；0、没写到的照 rows 的内容，都没有是 Excel 自己的
    freeze: ?u32 = null, // 上面冻住几行；不写是列名那一行
    filter: bool = false, // 列名上带筛选的箭头
};

/// 一张表的一整份：结构体的切片
@also_called("write", "encode", "dump", "export", "serialize", "to_xlsx", "from_records")
pub fn to_bytes(a: mem.Allocator, name: []const u8, items: []const $T, o: SheetOptions = .{}) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    var w = Writer.init(a, out.writer());
    defer w.deinit();
    const s = try w.sheet(name, o);
    try s.rows(items);
    try w.finish();
    return out.to_owned_slice();
}

/// 一份工作簿。写完一定要 finish
@also_called("Workbook", "ExcelWriter", "Builder")
pub const Writer = struct {
    arena: mem.Arena, // 表的名字、样式
    z: zip.Writer,
    names: List([]const u8),
    looks: List(Look), // 样式表里从 1 起的各种（0 是什么都没有的）
    now: SheetWriter,

    pub fn init(a: mem.Allocator, w: io.Writer) Writer {
        return .{
            .arena = .init(a),
            .z = .init(a, w),
            .names = .init(a),
            .looks = .init(a),
            .now = .{ .buf = .init(a), .merged = .init(a) }
        };
    }

    pub fn deinit(self: *Writer) void {
        self.now.buf.deinit();
        self.now.merged.deinit();
        self.looks.deinit();
        self.names.deinit();
        self.z.deinit();
        self.arena.deinit();
    }

    /// 开始下一张表，上一张就写完了。名字最多 31 个字，不能有 [ ] : * ? / \，不能重名（不分大小写）：不行的是 error.bad_sheet_name
    @also_called("add_sheet", "add_worksheet", "create_sheet", "new_sheet")
    pub fn sheet(self: *Writer, name: []const u8, o: SheetOptions = .{}) !*SheetWriter {
        try self.now.end();
        if (!good_name(name)) return error.bad_sheet_name;
        for x in self.names.items { if (text.eql_fold(x, name)) return error.bad_sheet_name; }
        const a = self.arena.allocator();
        self.names.push(mem.dupe(a, u8, name));
        var path: [48]u8 = undefined;
        try self.z.begin(.{ .path = try fmt.buf_print(&path, $"xl/worksheets/sheet{self.names.items.len}.xml") });
        const s = &self.now;
        s.* = .{ .book = self, .buf = s.buf, .merged = s.merged, .o = .{ ..o, .widths = mem.dupe(a, f64, o.widths) } };
        s.buf.clear();
        s.merged.clear();
        return s;
    }

    /// 写完了
    @also_called("close", "save", "end")
    pub fn finish(self: *Writer) !void {
        try self.now.end();
        if (self.names.items.len == 0) return error.no_sheets; // Excel 打不开一张表也没有的
        const a = self.arena.allocator();
        var types = List(u8).init(a);
        var sheets = List(u8).init(a);
        var links = List(u8).init(a);
        for name, i in self.names.items, [1 as usize ..) {
            types.print($"<Override PartName=\"/xl/worksheets/sheet{i}.xml\" ContentType=\"{main_type}.worksheet+xml\"/>");
            sheets.print($"<sheet name=\"");
            try escape(sheets.writer(), name);
            sheets.print($"\" sheetId=\"{i}\" r:id=\"rId{i}\"/>");
            links.print($"<Relationship Id=\"rId{i}\" Type=\"{office}/worksheet\" Target=\"worksheets/sheet{i}.xml\"/>");
        }
        const n = self.names.items.len;
        try self.part(
            "xl/workbook.xml",
            $"<workbook xmlns=\"{main_ns}\" xmlns:r=\"{office}\"><sheets>{sheets.items}</sheets><calcPr calcId=\"191029\" fullCalcOnLoad=\"1\"/></workbook>"
        );
        try self.part(
            "xl/_rels/workbook.xml.rels",
            $"<Relationships xmlns=\"{package}/relationships\">{links.items}<Relationship Id=\"rId{n + 1}\" Type=\"{office}/styles\" Target=\"styles.xml\"/></Relationships>"
        );
        try self.part(
            "_rels/.rels",
            $"<Relationships xmlns=\"{package}/relationships\"><Relationship Id=\"rId1\" Type=\"{office}/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>"
        );
        try self.styles(a);
        try self.part(
            "[Content_Types].xml",
            $"<Types xmlns=\"{package}/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"{main_type}.sheet.main+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"{main_type}.styles+xml\"/>{types.items}</Types>"
        );
        return self.z.finish();
    }

    fn part(self: *Writer, path: []const u8, s: fmt.Interp) !void {
        try self.z.begin(.{ .path });
        const w = self.z.writer();
        try w.write(declaration);
        try w.print(s);
    }

    fn styles(self: *Writer, @arena a: mem.Allocator) !void {
        var formats = List(u8).init(a);
        var all = List(u8).init(a);
        var fonts = List(u8).init(a);
        var fills = List(u8).init(a);
        var filled: usize = 2; // 头两种是规定的
        for x, i in self.looks.items, [0..) {
            const id = if (x.format.len == 0) 0 else 164 + i;
            if (id != 0) {
                formats.print($"<numFmt numFmtId=\"{id}\" formatCode=\"");
                try escape(formats.writer(), x.format);
                formats.print($"\"/>");
            }
            fonts.print($"<font>{if (x.bold) "<b/>" else ""}{if (x.italic) "<i/>" else ""}{if (x.underline) "<u/>" else ""}<sz val=\"{if (x.size > 0) x.size else 11}\"/>");
            if (x.color) |c| fonts.print($"<color rgb=\"FF{c & 0xffffff:06X}\"/>");
            fonts.append_slice("<name val=\"Calibri\"/><family val=\"2\"/></font>");
            if (x.fill) |c|
                fills.print($"<fill><patternFill patternType=\"solid\"><fgColor rgb=\"FF{c & 0xffffff:06X}\"/><bgColor indexed=\"64\"/></patternFill></fill>");
            all.print($"<xf numFmtId=\"{id}\" fontId=\"{i + 1}\" fillId=\"{if (x.fill != null) filled else 0}\" borderId=\"{x.border as u32}\" xfId=\"0\" applyNumberFormat=\"1\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\"");
            if (x.fill != null) filled += 1;
            if (x.align == .auto and !x.middle and !x.wrap) { all.append_slice("/>"); continue; }
            all.append_slice(" applyAlignment=\"1\"><alignment");
            if (x.align != .auto) all.print($" horizontal=\"{#tag_name(x.align)}\"");
            if (x.middle) all.append_slice(" vertical=\"center\"");
            if (x.wrap) all.append_slice(" wrapText=\"1\"");
            all.append_slice("/></xf>");
        }
        var lines = List(u8).init(a);
        for kind in [_][]const u8{ "thin", "medium" } {
            lines.append_slice("<border>");
            for side in [_][]const u8{ "left", "right", "top", "bottom" }
            { lines.print($"<{side} style=\"{kind}\"><color auto=\"1\"/></{side}>"); }
            lines.append_slice("<diagonal/></border>");
        }
        const count = formats.items.count("<numFmt ");
        const own = if (count == 0) "" else fmt.alloc_print(a, $"<numFmts count=\"{count}\">{formats.items}</numFmts>");
        const none = "<xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"";
        const face = "<sz val=\"11\"/><name val=\"Calibri\"/><family val=\"2\"/>";
        try self.part(
            "xl/styles.xml",
            $"<styleSheet xmlns=\"{main_ns}\">{own}<fonts count=\"{self.looks.items.len + 1}\"><font>{face}</font>{fonts.items}</fonts><fills count=\"{filled}\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill>{fills.items}</fills><borders count=\"3\"><border><left/><right/><top/><bottom/><diagonal/></border>{lines.items}</borders><cellStyleXfs count=\"1\">{none}/></cellStyleXfs><cellXfs count=\"{self.looks.items.len + 1}\">{none} xfId=\"0\"/>{all.items}</cellXfs><cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>"
        );
    }

    // 这种样子是第几个
    fn look(self: *Writer, x: Look) usize {
        if (x == Look{}) return 0;
        for y, i in self.looks.items, [1 as usize ..) { if (x == y) return i; }
        self.looks.push(.{ ..x, .format = mem.dupe(self.arena.allocator(), u8, x.format) });
        return self.looks.items.len;
    }
};

const declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n";
const main_ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main";
const office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
const package = "http://schemas.openxmlformats.org/package/2006";
const main_type = "application/vnd.openxmlformats-officedocument.spreadsheetml";

fn good_name(s: []const u8) bool {
    if (s.len == 0 or s.index_of_any("[]:*?/\\") != null or s[0] == '\'' or s[^1] == '\'') return false;
    var units: usize = 0; // 照 UTF-16 数
    for c in text.chars(s) { units += if (c > 0xffff) 2 else 1; }
    return units <= 31 and s.all(|c| => c >= 0x20);
}

/// 正在写的那张表（Writer.sheet 给的）
pub const SheetWriter = struct {
    book: ?*Writer = null, // null：没有开着的
    buf: List(u8), // 攒到 64 KB 压一次
    o: SheetOptions = .{},
    at: u32 = 0, // 写了几行
    started: bool = false, // <sheetData> 以前的写了没有
    named: ?struct { row: u32, last: u32, columns: usize } = null, // 列名在哪、那一片到第几行
    merged: List(u8), // 合并的格子，写在最后
    merges: u32 = 0,

    /// 一行：元组、数组、切片里一项一格，""、没有值的 ?T 空着。look 管这一行的每一格
    @also_called("append", "add_row", "write_row", "append_row", "push")
    pub fn row(self: *SheetWriter, values: $T, look: Look = .{}) !void {
        try self.start(&.{});
        try self.open();
        if (comptime #type_kind(T) == .slice or #type_kind(T) == .array) {
            for v, i in values, [0..) { try self.cell(i, v, look, ""); }
        } else for f, i in #fields(T), [0..) { try self.cell(i, #field(values, f.name), look.over(look_of(f)), ""); }
        return self.close();
    }

    /// 一串结构体，一个一行，一个字段一列；上面先写一行列名（.header = false 不写）
    @also_called("add_rows", "write_rows", "append_rows", "extend", "table")
    pub fn rows(self: *SheetWriter, items: []const $T) !void {
        if (comptime #type_kind(T) != .struct_)
            #compile_error($"xlsx: a table is made of structs, a field for each column, not {#type_name(T)}: write the rows one by one, 's.row(…)'");
        if (!self.started) {
            var wide: [#fields(T).len]f64 = undefined;
            for f, i in #fields(T), [0..) {
                wide[i] = if (#attr(f, Column)) |c| c.width else 0;
                if (i < self.o.widths.len and self.o.widths[i] != 0) wide[i] = self.o.widths[i];
                if (wide[i] != 0) continue;
                var most = if (self.o.header) text.width(json.outer_name(f.name)) else 0;
                for *x in items[0..#min(items.len, 200)] { most = #max(most, width_of(&#field(x, f.name))); }
                wide[i] = (most as f64 + 2).clamp(6, 60);
            }
            if (self.o.freeze == null and self.o.header) self.o.freeze = 1;
            try self.start(&wide);
        }
        if (self.o.header) {
            try self.open();
            for f, i in #fields(T), [0..) { try self.cell(i, json.outer_name(f.name), .{ .bold = true }, ""); }
            try self.close();
        }
        const top = self.at;
        var formats: [#fields(T).len][]const u8 = undefined;
        for f, i in #fields(T), [0..) {
            formats[i] = format_of(f);
            if (formats[i].len != 0) continue;
            var most: u32 = 0; // 金额一列的小数位数一样
            for *x in items[0..#min(items.len, 200)] { most = #max(most, scale_of(#field(x, f.name))); }
            if (most != 0) formats[i] = places(most);
        }
        for *x in items {
            try self.open();
            for f, i in #fields(T), [0..) { try self.cell(i, #field(x, f.name), look_of(f), formats[i]); }
            try self.close();
        }
        if (self.o.header) self.named = .{ .row = top, .last = self.at, .columns = #fields(T).len };
    }

    /// 合并一片格子，只留左上角的：s.merge("A1:D1")。大标题用
    pub fn merge(self: *SheetWriter, cells: []const u8) !void {
        self.merged.print($"<mergeCell ref=\"");
        try escape(self.merged.writer(), cells);
        self.merged.print($"\"/>");
        self.merges += 1;
    }

    /// 同 merge，照第几行第几列（从 0 数）、几行几列：算出来的合并用
    @also_called("merge_range", "merge_area")
    pub fn merge_cells(self: *SheetWriter, row: u32, column: u32, rows: u32, columns: u32) !void {
        if (rows == 0 or columns == 0 or rows == 1 and columns == 1) return;
        var at: [32]u8 = undefined;
        return self.merge(
            try fmt.buf_print(&at, $"{place(column)}{row + 1}:{place(column + columns - 1)}{row + rows}")
        );
    }

    fn start(self: *SheetWriter, wide: []const f64) !void {
        if (self.started) return;
        self.started = true;
        const b = &self.buf;
        b.print($"{declaration}<worksheet xmlns=\"{main_ns}\"><sheetViews><sheetView workbookViewId=\"0\"");
        const n = self.o.freeze ?? 0;
        if (n == 0) b.print($"/>")
        else b.print($"><pane ySplit=\"{n}\" topLeftCell=\"A{n + 1}\" activePane=\"bottomLeft\" state=\"frozen\"/></sheetView>");
        b.print($"</sheetViews><sheetFormatPr defaultRowHeight=\"15\"/>");
        const all = if (wide.len != 0) wide else self.o.widths;
        if (all.any(|x| => x != 0)) {
            b.print($"<cols>");
            for x, i in all, [1 as usize ..) {
                if (x != 0) b.print($"<col min=\"{i}\" max=\"{i}\" width=\"{x}\" customWidth=\"1\"/>");
            }
            b.print($"</cols>");
        }
        b.print($"<sheetData>");
    }

    fn open(self: *SheetWriter) !void {
        if (self.at == 1 << 20) return error.too_many_rows;
        self.at += 1;
        self.buf.print($"<row r=\"{self.at}\">");
    }

    fn close(self: *SheetWriter) !void {
        self.buf.append_slice("</row>");
        if (self.buf.items.len >= 65536) try self.flush();
    }

    fn flush(self: *SheetWriter) !void {
        try self.book.!.z.write(self.buf.items);
        self.buf.clear();
    }

    // 这张表写完了
    fn end(self: *SheetWriter) !void {
        if (self.book == null) return;
        try self.start(&.{});
        self.buf.print($"</sheetData>");
        if (self.o.filter)
            if (self.named) |h| self.buf.print($"<autoFilter ref=\"A{h.row}:{place(h.columns as u32 - 1)}{h.last}\"/>");
        if (self.merges != 0) self.buf.print($"<mergeCells count=\"{self.merges}\">{self.merged.items}</mergeCells>");
        self.buf.print($"</worksheet>");
        try self.flush();
        self.book = null;
    }

    fn cell(self: *SheetWriter, column: usize, v: $T, look: Look, format: []const u8) !void {
        if (comptime #type_kind(T) == .optional) { if (v) |x| try self.cell(column, x, look, format); return; }
        else if (comptime #has_decl(T, "own_look")) return self.cell(column, v.value, v.look.over(look), format)
        else if (comptime T == Link) {
            const link = Look{ .color = 0x0563c1, .underline = true };
            return if (v.url.len > 255) self.cell(column, v.text, look, format)
                else self.link(column, v, look.over(link));
        }
        else if (comptime #type_kind(T) == .union_ and T != Cell and !#has_method(T, "format")) { // 自己的 Text | Date | Link：照里面那个写
            for f in #fields(T) {
                if (#tag_name(v) != f.name) continue;
                if (comptime f.type != void) (try self.cell(column, #field(v, f.name), look, format));
            }
            return;
        }
        else if (comptime T == Cell) {
            switch (v) {
                .empty => {},
                .text, .fault => |s| try self.cell(column, s, look, format),
                .number => |x| try self.cell(column, x, look, format),
                .flag => |x| try self.cell(column, x, look, format),
                .time => |x| try self.cell(column, x, look, format),
                .span => |x| try self.cell(column, x, look, format),
            }
            return;
        }
        if (comptime T == []const u8) if (v.len == 0) return; // "" 是空着的一格
        if (column >= 1 << 14) return error.too_many_columns;
        const b = &self.buf;
        const asked: []const u8 = if (look.format.len != 0) look.format else format;
        const own: []const u8 = if (asked.len != 0) asked
            else if (comptime T == Date) "yyyy\\-mm\\-dd"
            else if (comptime T == DateTime) "yyyy\\-mm\\-dd\\ hh:mm:ss"
            else if (comptime T == TimeOfDay) "hh:mm:ss"
            else if (comptime T == Duration) "[hh]:mm:ss"
            else if (comptime decimal.is_decimal(T)) places(scale_of(v))
            else "";
        b.print($"<c r=\"{place(column as u32)}{self.at}\"");
        const style = self.book.!.look(.{ ..look, .format = own });
        if (style != 0) b.print($" s=\"{style}\"");
        if (comptime T == Formula) {
            b.append_slice(switch (v.value) {
                .text => " t=\"str\"",
                .flag => " t=\"b\"",
                .fault => " t=\"e\"",
                else => ""
            });
            b.append_slice("><f>");
            try escape(b.writer(), v.text.strip_prefix("=") ?? v.text);
            b.append_slice("</f>");
            switch (v.value) {
                .empty => {},
                .text, .fault => |s| { b.append_slice("<v>"); try escape(b.writer(), s); b.append_slice("</v>"); },
                .number => |x| if (x.is_finite()) b.print($"<v>{x}</v>"),
                .flag => |x| b.print($"<v>{if (x) 1 else 0}</v>"),
                .time => |x| b.print($"<v>{day_number(x)}</v>"),
                .span => |x| b.print($"<v>{x.ns as f64 / 86400e9}</v>"),
            }
            b.append_slice("</c>");
        } else if (comptime T == Date) b.print($"><v>{day_number(v.at())}</v></c>")
        else if (comptime T == DateTime) b.print($"><v>{day_number(v)}</v></c>")
        else if (comptime T == TimeOfDay)
            b.print($"><v>{((v.hour as u32 * 60 + v.minute) * 60 + v.second) as f64 / 86400 + v.nanos as f64 / 86400e9}</v></c>")
        else if (comptime T == Duration) b.print($"><v>{v.ns as f64 / 86400e9}</v></c>")
        else if (comptime T == bool) b.print($" t=\"b\"><v>{if (v) 1 else 0}</v></c>")
        else if (comptime #type_kind(T) == .int) {
            const n = v as i128;
            if (n > -1_000_000_000_000_000 and n < 1_000_000_000_000_000) b.print($"><v>{n}</v></c>")
            else try self.words($"{n}");
        } else if (comptime #type_kind(T) == .float) {
            const x = v as f64;
            if (x.is_finite()) b.print($"><v>{x}</v></c>") else b.append_slice(" t=\"e\"><v>#NUM!</v></c>");
        } else if (comptime decimal.is_decimal(T)) {
            var buf: [600]u8 = undefined;
            const s = try fmt.buf_print(&buf, $"{v}");
            var digits: usize = 0;
            for c in s { if (c >= '0' and c <= '9' and (digits != 0 or c != '0')) digits += 1; }
            if (digits <= 15) b.print($"><v>{s}</v></c>") else try self.words($"{s}");
        } else if (comptime T == []const u8 or T == []u8 or T == [:0]const u8) try self.words($"{v}")
        else if (comptime #type_kind(T) == .enum_) try self.words($"{#tag_name(v)}")
        else try self.words($"{v}");
    }

    // 写成 HYPERLINK 公式，连显示的字一起：不用另开一份关系表，别的程序也读得到字
    fn link(self: *SheetWriter, column: usize, v: Link, look: Look) !void {
        const b = &self.buf;
        b.print($"<c r=\"{place(column as u32)}{self.at}\" s=\"{self.book.!.look(look)}\" t=\"str\"><f>HYPERLINK(");
        for s, i in [_][]const u8{ v.url, v.text[0..#min(v.text.len, 255)] }, [0..) {
            b.append_slice(if (i == 0) "&quot;" else ",&quot;");
            var rest = s;
            while (rest.index_of("\"")) |at| { // 公式里的引号写两个
                try escape(b.writer(), rest[0..at]);
                b.append_slice("&quot;&quot;");
                rest = rest[at + 1 ..];
            }
            try escape(b.writer(), rest);
            b.append_slice("&quot;");
        }
        b.append_slice(")</f><v>");
        try escape(b.writer(), v.text);
        b.append_slice("</v></c>");
    }

    fn words(self: *SheetWriter, s: fmt.Interp) !void {
        self.buf.append_slice(" t=\"inlineStr\"><is><t xml:space=\"preserve\">");
        var e = Escaping{ .w = self.buf.writer() };
        try (&e as io.Writer).print(s);
        if (e.units > 32767) return error.text_too_long; // 一格最多这么多字
        self.buf.append_slice("</t></is></c>");
    }
};

fn format_of(comptime f: #StructField) []const u8 { return if (#attr(f, Column)) |c| c.format else ""; }
fn look_of(comptime f: #StructField) Look {
    return if (#attr(f, Column)) |c| (if (c.format.len == 0) c.look else .{ ..c.look, .format = c.format }) else .{};
}

// 几位小数的金额怎么显示：有小数的至少两位
fn places(scale: u32) []const u8 {
    const all = "0.000000000000";
    return if (scale == 0) "0" else all[0 .. 2 + (scale as usize).clamp(2, all.len - 2)];
}

// 十进制的有几位小数；别的类型是 0
fn scale_of(v: $T) u32 {
    if (comptime #type_kind(T) == .optional) return if (v) |x| scale_of(x) else 0
    else if (comptime decimal.is_decimal(T)) {
        const U = #Int(.unsigned, #bits(T));
        return decimal.scale_of(U, #bit_cast(U, v));
    } else return 0;
}

// 从 1899-12-30 起的天数，不满一天的是小数
fn day_number(t: DateTime) f64 {
    const ms = (DateTime{ ..t, .offset = 0 }).to_unix_ms() + 25569 * 86_400_000;
    const days = ms as f64 / 86_400_000;
    return if (days < 61) days - 1 else days; // 1900 年 2 月以前的差一天
}

// 显示出来大约几个字符宽（中文算两个）
fn width_of(v: *const $T) usize {
    if (comptime #type_kind(T) == .optional) return if (v.*) |x| width_of(&x) else 0
    else if (comptime T == []const u8) return text.width(v.*)
    else if (comptime T == Date) return 10
    else if (comptime T == DateTime) return 19
    else if (comptime #type_kind(T) == .enum_) return #tag_name(v.*).len
    else {
        var buf: [64]u8 = undefined;
        const s = fmt.buf_print(&buf, $"{v.*}") catch return 60;
        return text.width(s);
    }
}

fn escape(w: io.Writer, s: []const u8) !void {
    var e = Escaping{ .w };
    return e.write(s);
}

// 写进 XML 的字：< > & " 换掉；XML 装不下的控制字符写成 Excel 的 _x0007_，字里本来就有 _x0041_ 这种的把 _ 也写成它
const Escaping = struct {
    w: io.Writer,
    units: usize = 0, // 照 UTF-16 数写了几个字

    pub fn write(self: *Escaping, s: []const u8) !void {
        var from: usize = 0;
        for c, i in s, [0..) {
            if (c & 0xc0 != 0x80) self.units += if (c >= 0xf0) 2 else 1;
            const new: []const u8 = switch (c) {
                '<' => "&lt;",
                '>' => "&gt;",
                '&' => "&amp;",
                '"' => "&quot;",
                '\t', '\n' => continue,
                '_' => if (s.len > i + 6 and s[i + 1] == 'x' and s[i + 6] == '_') "_x005F_" else continue,
                else => if (c < 0x20) "" else continue,
            };
            try self.w.write(s[from..i]);
            if (new.len != 0) try self.w.write(new) else try self.w.print($"_x{c:04X}_");
            from = i + 1;
        }
        return self.w.write(s[from..]);
    }

    pub fn flush(self: *Escaping) !void { return self.w.flush(); }
};
