//*
数据库驱动共用的小零件（docs/db.md）：

- `decode(Row, src)`：按位置把当前一行解码成结构体——Row 的字段顺序就是 select 的列顺序，每个字段向 src 要 `column(T, i)`；
  src 是驱动自己的行 / 语句（SQLite 的 `Stmt`、PG / MySQL 的结果行适配器），只要有 `fn column(self, T: type, i: i32) !T`；
- `parse_text(T, cell)`：文本协议里的一个值（PostgreSQL 的简单查询、MySQL 的 COM_QUERY 给的都是文本）转成 T：bool、整数、浮点、文本 / 字节（不拷）、`?T`（cell 是 null 就是 null）。

错误统一这几个名字（驱动各自还有连接、协议的错误）：`type_mismatch`（这一列的类型和字段对不上）、`out_of_range`（值放不进目标类型）、`null_value`（NULL 给了不可空的字段）、`bad_value`（文本不是这个类型的写法）。

    const Row = struct { name: []const u8, age: ?i64 };
    var row = try db.decode(Row, &stmt);
*//

import std.core.fmt;

/// 按位置把当前一行解码成 Row
pub fn decode(Row: type, src: $S) !Row {
    var out: Row = undefined;
    var i: i32 = 0;
    for f in #fields(Row) {
        #field(out, f.name) = try src.column(f.type, i);
        i += 1;
    }
    return out;
}

/// 文本协议的一个值转成 T；cell 是 null 表示 NULL
pub fn parse_text(T: type, cell: ?[]const u8) !T {
    if (#type_kind(T) == .optional) {
        const s = cell ?? return null;
        return try parse_text(#elem(T), s);
    }
    const s = cell ?? return error.null_value;
    if (#type_kind(T) == .bool) {
        if (s == "t" or s == "true" or s == "1" or s == "T" or s == "TRUE") return true;
        if (s == "f" or s == "false" or s == "0" or s == "F" or s == "FALSE") return false;
        return error.bad_value;
    } else if (#type_kind(T) == .int) {
        return fmt.parse_int(T, s, 10) catch |e| return if (e == error.overflow) error.out_of_range else error.bad_value;
    } else if (#type_kind(T) == .float) {
        return fmt.parse_float(T, s) catch return error.bad_value;
    } else {
        return s; // 文本 / 字节：指着驱动的缓冲，只到下一次读之前有效
    }
}

const FakeRow = struct {
    cells: []const ?[]const u8,

    pub fn column(self: *const FakeRow, T: type, i: i32) !T {
        return parse_text(T, self.cells[i as usize]);
    }
};

test "文本值转类型" {
    try #expect((try parse_text(i32, "-42")) == -42);
    try #expect((try parse_text(u8, "255")) == 255);
    try #expect((try parse_text(f64, "2.5")) == 2.5);
    try #expect((try parse_text(bool, "t")) and !(try parse_text(bool, "0")));
    try #expect((try parse_text([]const u8, "abc")) == "abc");
    try #expect((try parse_text(?i64, null)) == null);
    try #expect((try parse_text(?i64, "7")).! == 7);
}

fn err_of(T: type, cell: ?[]const u8) ?anyerror {
    _ = parse_text(T, cell) catch |e| return e;
    return null;
}

test "文本值转类型的错误" {
    try #expect(err_of(u8, "256").! == error.out_of_range);
    try #expect(err_of(i32, "x1").! == error.bad_value);
    try #expect(err_of(i32, null).! == error.null_value);
    try #expect(err_of(bool, "maybe").! == error.bad_value);
}

test "按位置解码一行" {
    const Row = struct { name: []const u8, age: ?i64, ok: bool };
    const cells = [_]?[]const u8{ "ada", null, "t" };
    const src = FakeRow{ .cells = cells[0..] };
    const r = try decode(Row, &src);
    try #expect(r.name == "ada" and r.age == null and r.ok);
}
