//*
Excel 的 .xlsx（2026-12-31 自己定的）：读别人发来的，导出给同事看的。WPS、LibreOffice、Numbers、在线表格存的也是它。

    import std.xlsx;

    // 读：列照名字对，中文的列名写在反引号里；上面有大标题的，自己找列名在哪一行
    const Order = struct { id: u32, `客户`: []const u8, price: d128, day: Date, note: ?[]const u8 };
    const orders = try xlsx.parse(Order, a, bytes);                 // 头一张表；别的写 .{ .sheet = "十二月" }

    // 不知道有哪些列：一行行的格子
    const book = try xlsx.open(a, bytes);
    for *s in book.sheets { io.println($"{s.name}"); }
    var it = try book.sheets[0].reader(a);                          // 整张要的写 .rows(a)
    defer it.deinit();
    while (try it.next()) |cells| { … cells[0] … }

    // 写：结构体的切片就是一张表（列名加粗、冻住、列宽照内容）
    try io.write_atomic(fs, a, "orders.xlsx", try xlsx.to_bytes(a, "订单", orders));

    // 几张表、合计、自己的样子；边写边出，几十万行的不攒在内存里
    var out = xlsx.Writer.init(a, w);                               // w 是文件、HTTP 的回答
    defer out.deinit();
    const s = try out.sheet("订单", .{});
    try s.rows(orders);
    try s.row(.{ "合计", "", xlsx.Formula{ .text = "SUM(C2:C48)" } }, .{ .bold = true });
    try out.finish();

格子的类型：文字、数、是不是、日期（Date、DateTime）、几点（TimeOfDay）、多久（Duration）、枚举（成员名）、?T（空着）、有 format 的（文字）；
联合照里面装着的那个写：一行里每格各是各的时，写成 union(enum) { empty, text: []const u8, number: f64, link: xlsx.Link } 的切片。
表格里的数只有 15 位有效数字：更长的整数（身份证号、订单号）写成文字，不然后面几位变成 0。金额写 d64 / d128，照它有几位小数显示。
给一个字段定样子：@xlsx.Column(.{ .format = "¥#,##0.00", .width = 14 }) price: d128。一行的样子写在 row 的第二个：底色、字色、边框、对齐、
折行（Look）；只管一格的 xlsx.styled(值, .{ .fill = 0xfff2cc })；点得开的 xlsx.Link{ .text, .url }。

不做：.xls（2003 以前的）和 .xlsb、加了密码的、图表和图片、公式不替你算（读的是上次存下来的结果，写的让 Excel 打开时算）。
*//
pub import .read.{Book, Sheet, Rows, Cell, FormulaAt, Diagnostic, ParseOptions, ReadOptions, Place, open, parse, place};
pub import .write.{Writer, SheetWriter, SheetOptions, Look, Column, Formula, Link, Styled, styled, to_bytes};

import std.compress.zip;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.core.time.{Date, DateTime, Duration, TimeOfDay};

const Kind = enum { cup, umbrella };
const Order = struct {
    id: u64,
    `客户 名`: []const u8,
    kind: Kind,
    price: d128,
    @Column(.{ .format = "0.0%", .width = 9 })
    rate: f64,
    day: Date,
    at: ?DateTime,
    open: TimeOfDay = comptime .of(9, 0),
    spent: Duration,
    paid: bool,
    note: ?[]const u8,
};

fn samples() [2]Order {
    return .{
        .{
            .id = 123456789012345678, .`客户 名` = " 林 <一> & \"二\" ", .kind = .umbrella, .price = 0.1, .rate = 0.125,
            .day = .{ .year = 2026, .month = 12, .day = 31 },
            .at = DateTime{ .year = 2026, .month = 12, .day = 31, .hour = 13, .minute = 5, .second = 9 },
            .open = .of(9, 30), .spent = .from_minutes(1501), .paid = true, .note = "a\nb\x07 _x0041_ 😀"
        },
        .{
            .id = 7, .`客户 名` = "王", .kind = .cup, .price = -1234567.891, .rate = 1,
            .day = .{ .year = 1900, .month = 1, .day = 15 },
            .at = null,
            .open = .of(0, 0),
            .spent = .zero,
            .paid = false,
            .note = null
        },
    };
}

test "写出去读回来一样：各种类型、中文列名、特别的字、1900 年初" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const all = samples();
    const back = try parse(Order, a, try to_bytes(a, "订单", all[0..]));
    try #expect(back.len == 2);
    for x, y in back, all {
        try #expect(x.id == y.id
            and x.`客户 名` == y.`客户 名`
            and x.kind == y.kind
            and x.price == y.price
            and x.rate == y.rate);
        try #expect(x.day == y.day and x.at == y.at and x.open == y.open and x.spent == y.spent and x.paid == y.paid);
        try #expect((x.note ?? "-") == (y.note ?? "-"));
    }
}

test "样子：底色、字色、边框、对齐、折行、只管一格的、链接、联合一格格各是各的；读回来是看到的字" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const Any = union(enum) { empty, text: []const u8, number: f64, link: Link };
    const Item = struct {
        name: []const u8,
        @Column(.{ .format = "0.0%", .look = .{ .align = .center, .color = 0x1f7a3a } }) rate: f64
    };
    var out = List(u8).init(al);
    var w = Writer.init(al, out.writer());
    defer w.deinit();
    const s = try w.sheet("样子", .{ .widths = &.{ 12, 20 } });
    try s.row(.{ "大标题", "" }, .{ .bold = true, .size = 16, .fill = 0xe8eef7, .align = .center, .middle = true });
    try s.merge_cells(0, 0, 1, 2);
    try s.rows(&[_]Item{ .{ .name = "甲", .rate = 0.25 }, .{ .name = "乙", .rate = 1 } });
    try s.row(.{ "合计", styled(1.25 as f64, .{ .color = 0xc00000, .format = "0.00" }) }, .{
        .bold = true,
        .border = .thin
    });
    const mixed = [_]Any{
        .{ .text = "第一行\n第二行" },
        .{ .number = 3 },
        .empty,
        .{ .link = .{ .text = "说\"明\" & 更多", .url = "https://a.b/?x=1&y=2" } }
    };
    try s.row(mixed[0..], .{ .wrap = true });
    try w.finish();
    const book = try open(al, out.items);
    const rows = try book.sheets[0].rows(al);
    try #expect(rows[0][0].text == "大标题" and rows[2][1].number == 0.25 and rows[4][1].number == 1.25);
    try #expect(rows[5][0].text == "第一行\n第二行" and rows[5][1].number == 3 and rows[5][2] is .empty);
    try #expect(rows[5][3].text == "说\"明\" & 更多");
}

test "几张表：合计、合并、标题在上面；列名自己找，少一列、写错一格说清是哪里" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var out = List(u8).init(a);
    var w = Writer.init(a, out.writer());
    defer w.deinit();
    var s = try w.sheet("说明", .{ .widths = &.{30} });
    try s.row(.{"看下一张"});
    s = try w.sheet("Q&A 表", .{});
    try s.merge("A1:C1");
    try s.row(.{"十二月"}, .{ .bold = true });
    try s.row(.{ "", "name", "price" });
    try s.row(.{ "", "茶", 12.50 as d64 });
    try s.row(.{ "", "", "" });
    try s.row(.{ "", 13800138000 as u64, 3 as i32 });
    try s.row(.{ "合计", "", Formula{ .text = "=SUM(C3:C5)" } });
    try #expect_error(error.bad_sheet_name, w.sheet("a/b"));
    try #expect_error(error.bad_sheet_name, w.sheet("q&a 表"));
    _ = try w.sheet("空的");
    try w.finish();
    const Item = struct { name: []const u8, price: d64 = 1, count: ?u32 };
    const book = try open(a, out.items);
    try #expect(book.sheets.len == 3 and book.sheets[1].name == "Q&A 表" and (try book.sheets[2].rows(a)).len == 0);
    const rows = try book.sheet("Q&A 表").!.rows(a);
    try #expect(rows.len == 6 and rows[3].len == 0 and rows[4][1].number == 13800138000 and rows[5].len == 1);
    try #expect_error(error.missing_column, parse(Item, a, out.items));
    var d = Diagnostic{};
    const Wrong = struct { name: []const u8, price: d64, cost: u32 };
    try #expect_error(error.missing_column, parse(Wrong, a, out.items, .{ .sheet = "Q&A 表", .diag = &d }));
    try #expect(d.message().contains("no column is named") and d.column == "cost");
    const Whole = struct { name: []const u8, price: u8 };
    try #expect_error(error.not_whole, parse(Whole, a, out.items, .{ .sheet = "Q&A 表", .diag = &d }));
    try #expect(d.message() == "C3 (price): '12.5' isn't a whole number (u8)");
    try #expect_error(error.no_such_sheet, parse(Item, a, out.items, .{ .sheet = "x" }));
}

// 只有这几份 XML 的一本：读的时候要认的写法
test fn made(
    a: mem.Allocator, sheet: []const u8, styles: []const u8 = "", words: []const u8 = "", extra: []const u8 = ""
) ![]u8 {
    const rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
    return zip.write(a, &.{
        .{
            .path = "_rels/.rels",
            .data = fmt.alloc_print(
                a,
                $"<Relationships><Relationship Id='a' Type='{rel}/officeDocument' Target='/xl/workbook.xml'/></Relationships>"
            )
        },
        .{
            .path = "xl/workbook.xml",
            .data = fmt.alloc_print(
                a,
                $"<x:workbook xmlns:x='m' xmlns:r='{rel}'><x:workbookPr {extra}/><x:sheets><x:sheet name='S' r:id='s'/></x:sheets></x:workbook>"
            )
        },
        .{
            .path = "xl/_rels/workbook.xml.rels",
            .data = fmt.alloc_print(
                a,
                $"<Relationships><Relationship Id='s' Type='{rel}/worksheet' Target='worksheets\\Sheet1.xml'/><Relationship Id='t' Type='{rel}/styles' Target='styles.xml'/><Relationship Id='w' Type='{rel}/sharedStrings' Target='sharedStrings.xml'/></Relationships>"
            )
        },
        .{ .path = "xl/worksheets/sheet1.xml", .data = sheet },
        .{ .path = "xl/styles.xml", .data = if (styles.len != 0) styles else "<styleSheet/>" },
        .{ .path = "xl/sharedStrings.xml", .data = if (words.len != 0) words else "<sst/>" },
    });
}

test "带打开密码的直接读成结构体" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Pay = struct { `姓名`: []const u8, `金额`: f64 };
    const rows = try parse(Pay, a, #embed_file("testdata/locked.xlsx"), .{ .password = "口令 1" });
    try #expect(rows.len == 1 and rows[0].`姓名` == "张三" and rows[0].`金额` == 1234.5);
    try #expect_error(error.needs_password, parse(Pay, a, #embed_file("testdata/locked.xlsx")));
}

test "别人写的：没有 r、带前缀、共用的文字、日期的格式、1904、公式的错" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const styles = "<styleSheet><numFmts><numFmt numFmtId='200' formatCode='yyyy\"年\"m\"月\"'/></numFmts><cellStyleXfs><xf numFmtId='14'/></cellStyleXfs><cellXfs><xf numFmtId='0'/><xf numFmtId='200'/><xf numFmtId='46'/><xf numFmtId='20'/></cellXfs></styleSheet>";
    const words = "<sst><si><t>一</t><rPh><t>yi</t></rPh></si><si><r><t>a </t></r><r><t xml:space='preserve'> b_x000D_</t></r></si></sst>";
    const doc = "<x:worksheet xmlns:x='m'><x:sheetData><x:row><x:c t='s'><x:v>1</x:v></x:c><x:c t='s'><x:v>0</x:v></x:c><x:c r='E1' s='1'><x:v>46387</x:v></x:c><x:c s='2'><x:v>1.5</x:v></x:c><x:c s='3'><x:v>0.25</x:v></x:c></x:row><x:row r='4'><x:c t='e'><x:f>1/0</x:f><x:v>#DIV/0!</x:v></x:c><x:c t='b'><x:v>1</x:v></x:c><x:c t='str'><x:v>f</x:v></x:c><x:c t='s'><x:v>99</x:v></x:c></x:row></x:sheetData></x:worksheet>";
    const book = try open(a, try made(a, doc, styles, words));
    var said = List(u8).init(a);
    for r in try book.sheets[0].rows(a) { for c in r { said.print($"[{c}]"); } said.print($"|"); }
    try #expect(said.items.contains("[a b\r][一]"));
    const rows = try book.sheets[0].rows(a);
    try #expect(rows.len == 4 and rows[1].len == 0 and rows[0][3] is .empty and rows[3].len == 3);
    try #expect(rows[0][4].to_text(a) == "2026-12-31"
        and rows[0][5].to_text(a) == "36:00:00"
        and rows[0][6].to_text(a) == "06:00:00");
    try #expect(rows[3][0].fault == "#DIV/0!" and rows[3][1].flag and rows[3][2].text == "f");
    const old = try open(
        a,
        try made(
            a,
            "<worksheet><sheetData><row r='1'><c s='1'><v>0.5</v></c><c s='1'><v>44925</v></c></row></sheetData></worksheet>",
            styles, "", "date1904='1'"
        )
    );
    const o = try old.sheets[0].rows(a);
    try #expect(o[0][0].to_text(a) == "12:00:00" and o[0][1].to_text(a) == "2026-12-31");
    for bad in [_][]const u8{
        "<worksheet><sheetData><row r='2'><c/></row><row r='1'/>", "<worksheet><row r='9999999'/></worksheet>",
        "<worksheet><row>"
    } {
        const b = try open(a, try made(a, bad));
        if (b.sheets[0].rows(a)) |_| return error.accepted else |_| {}
    }
    try #expect_error(error.not_xlsx, open(a, "\xd0\xcf\x11\xe0rest")); // 像 .xls，其实是坏的
    try #expect_error(error.not_xlsx, open(a, "hello"));
}

test "公式：原文读得到，拖出来的一串各自挪好；写的时候带上算好的值" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const b = try open(a, try made(a, "<worksheet><sheetData>"
        ++ "<row r='2'><c r='B2'><f t='shared' ref='B2:C4' si='0'>A1*$A$1+SUM(A:A,$2:3)&amp;\"A1\"&amp;'A1 ''x'!A1&amp;LOG10(A1)&amp;T1[a1]</f><v>1</v></c><c r='D2'><v>5</v></c></row>"
        ++ "<row r='4'><c r='C4'><f t='shared' si='0'/><v>2</v></c><c r='D4' t='str'><f>A4&amp;\"!\"</f><v>好!</v></c></row>"
        ++ "<row r='5'><c r='A5'><f t='shared' si='9'/><v>3</v></c></row></sheetData></worksheet>"));
    const all = try b.sheets[0].formulas(a);
    try #expect(all.len == 3); // 没有头一个的那串不给
    try #expect(fmt.alloc_print(a, $"{all[0]}") == "B2: A1*$A$1+SUM(A:A,$2:3)&\"A1\"&'A1 ''x'!A1&LOG10(A1)&T1[a1]");
    try #expect(fmt.alloc_print(a, $"{all[1]}") == "C4: B3*$A$1+SUM(B:B,$2:5)&\"A1\"&'A1 ''x'!B3&LOG10(B3)&T1[a1]");
    try #expect(all[2].row == 3 and all[2].column == 3 and all[2].text == "A4&\"!\"");

    var out = List(u8).init(a);
    var w = Writer.init(a, out.writer());
    defer w.deinit();
    const s = try w.sheet("算");
    try s.row(.{ 2 as i32, 3 as i32, Formula{ .text = "=A1*B1", .value = .{ .number = 6 } } });
    try s.row(.{
        Formula{ .text = "\"<\"&A1", .value = .{ .text = "<2" } },
        Formula{ .text = "A1>1", .value = .{ .flag = true } }
    });
    try s.row(.{ Formula{ .text = "1/0", .value = .{ .fault = "#DIV/0!" } }, Formula{ .text = "A1" } });
    try w.finish();
    const again = (try open(a, out.items)).sheets[0];
    const rows = try again.rows(a);
    try #expect(rows[0][2].number == 6
        and rows[1][0].text == "<2"
        and rows[1][1].flag
        and rows[2][0].fault == "#DIV/0!");
    try #expect(rows[2].len == 1); // 没给值的读到的是空着
    const wrote = try again.formulas(a);
    try #expect(wrote.len == 5 and wrote[0].text == "A1*B1" and wrote[1].text == "\"<\"&A1");
}

fuzz "乱改过的 .xlsx 只给错误，不崩" |data| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const i = data.index_of_byte(0) ?? data.len;
    const bytes = try made(
        a, data[0..i], "<styleSheet><cellXfs><xf numFmtId='14'/><xf numFmtId='46'/></cellXfs></styleSheet>",
        data[#min(i + 1, data.len)..]
    );
    const book = open(a, bytes) catch return;
    const rows = book.sheets[0].rows(a) catch return;
    for r in rows { for c in r { _ = c.to_text(a); } }
    const Any = struct { a: ?[]const u8, b: ?d128, c: ?u8, d: ?Date };
    _ = book.sheets[0].parse(Any, a, .{ .header = 1 }) catch return;
}
