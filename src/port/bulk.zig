//! 移植自 easy-query-ts `packages/pg/test/bulk.ts`（提交 817d60b）：多行插入达到 100 行时是一条 UNNEST。
//! 和原版的不同：原版一张表装了所有列类型，这边用 fixture 的 User（文字、可空整数、JSON、时刻）和 Item（小数、日期），
//! uuid、字节、原生枚举这几种列类型在 P5；每列传一个文字数组，库里 CAST 成列的类型。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// bulk.ts:34 inserts 150 rows of every column type in one statement and reads them back unchanged
test "150 行一条语句插入，读回来不变" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    const Row = struct { name: []const u8, age: ?i32, company_id: ?i64, attrs: fixture.Attrs, created_at: orm.DateTime };
    const rows = try arena.alloc(Row, 150);
    for (rows, 0..) |*r, i| {
        const tags: []const []const u8 = if (i == 0) &.{} else &.{ "a", try arena.print("t{d}", .{i}) };
        r.* = .{
            .name = if (i == 7) "quote \" and , comma" else try arena.print("row {d}", .{i}),
            .age = if (i % 3 == 0) null else @intCast(i),
            .company_id = null,
            .attrs = .{ .tags = tags },
            .created_at = orm.DateTime.fromUnixMillis(1_793_000_000_000 + @as(i64, @intCast(i))),
        };
    }
    var rec: fixture.Recorder = .{ .db = env.db };
    _ = try chain.insert(fixture.User).values(@as([]const Row, rows)).execute(&rec, arena);
    try expectEqual(1, rec.statements.items.len);
    try expect(std.mem.find(u8, rec.statements.items[0], "FROM UNNEST(CAST($1 AS text[])") != null);
    try expectEqual(5, rec.params.items[0].len);
    const back = try chain.from(fixture.User).orderBy(.{refs.user.id}).toList(env.db, arena);
    try expectEqual(150, back.len);
    for (back, rows) |b, r| {
        try expectEqualStrings(r.name, b.name);
        try expectEqual(r.age, b.age);
        try expectEqual(r.created_at, b.created_at);
        try expectEqual(r.attrs.tags.len, b.attrs.tags.len);
        for (r.attrs.tags, b.attrs.tags) |x, y| try expectEqualStrings(x, y);
    }
    // 小数、日期：Item
    const IRow = struct { id: i32, name: []const u8, price: []const u8, stock: i32, day: orm.Date, at: orm.DateTime };
    const items = try arena.alloc(IRow, 120);
    for (items, 0..) |*it, i| it.* = .{ .id = @intCast(i + 1), .name = "x", .price = try arena.print("{d}.25", .{i}), .stock = @intCast(i), .day = try orm.Date.parse("2026-10-30"), .at = orm.DateTime.fromUnixMillis(0) };
    _ = try chain.insert(fixture.Item).values(@as([]const IRow, items)).execute(env.db, arena);
    const iback = try chain.from(fixture.Item).orderBy(.{refs.item.id}).toList(env.db, arena);
    try expectEqual(120, iback.len);
    try expect(iback[3].price.eql(try orm.Decimal(10, 2).parse("3.25")));
    try expectEqualStrings("2026-10-30", try arena.print("{f}", .{iback[3].day}));
    // 99 行以下照旧是 VALUES
    rec.statements.clearRetainingCapacity();
    _ = try chain.insert(fixture.User).values(rows[0..2]).execute(&rec, arena);
    try expect(std.mem.find(u8, rec.statements.items[0], "VALUES") != null);
}
