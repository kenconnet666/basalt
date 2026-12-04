//! 移植自 easy-query-ts `packages/test/test/one-of-many.test.ts`（提交 817d60b）：对多导航里取一条当一对一。
//! 和原版的不同：关系是实体上的 `orm.oneOfMany(Book, .books, .{ .order = .{…}, .where = .{…} })`；写错的导航是编译错误
//! （src/compile_errors.zig）；include 整行是 select 里同名的可空嵌套对象。「不能保存」跟聚合保存在 P4。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Author = fixture.Author;
const Book = fixture.Book;
const a = refs.author;

/// 三位作者（cat 没有书）、五本书（b3 没发布，b4 和 b5 同一年同价）、b1 在两个书架上
fn open() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const authors = [_]Author{ .{ .id = 1, .name = "ann" }, .{ .id = 2, .name = "ben" }, .{ .id = 3, .name = "cat" } };
    _ = try chain.insert(Author).values(@as([]const Author, &authors)).execute(db, arena);
    const books = [_]Book{
        book(1, 1, 30, 2020, true),
        book(2, 1, 80, 2022, true),
        book(3, 1, 50, 2024, false),
        book(4, 2, 20, 2021, true),
        // 同一年：按主键定下第一条
        book(5, 2, 20, 2021, true),
    };
    _ = try chain.insert(Book).values(@as([]const Book, &books)).execute(db, arena);
    const shelves = [_]fixture.Shelf{ .{ .id = 1, .book_id = 1, .floor = 3 }, .{ .id = 2, .book_id = 1, .floor = 1 } };
    _ = try chain.insert(fixture.Shelf).values(@as([]const fixture.Shelf, &shelves)).execute(db, arena);
    return env;
}

fn book(id: i32, author_id: i32, price: i32, year: i32, published: bool) Book {
    const titles = [_][]const u8{ "b0", "b1", "b2", "b3", "b4", "b5" };
    return .{ .id = id, .author_id = author_id, .title = titles[@intCast(id)], .price = price, .year = year, .published = published };
}

fn expectTitles(expected: []const ?[]const u8, got: anytype) !void {
    try expectEqual(expected.len, got.len);
    for (expected, got) |e, g| {
        if (e) |s| try expectEqualStrings(s, g.?) else try expectEqual(null, g);
    }
}

// one-of-many.test.ts:85 像一对一一样点列：最新的、最贵的，没有子项时为 null
test "像一对一一样点列：最新的、最贵的，没有子项时为 null" {
    var env = try open();
    defer env.deinit();
    const rows = try chain.from(Author).orderBy(.{a.id}).select(struct { name: []const u8, latest: ?[]const u8, priciest: ?[]const u8 }, .{
        .latest = a.latest_book().title,
        .priciest = a.priciest_book().title,
    }).toList(env.db, env.arena());
    try expectEqual(3, rows.len);
    try expectEqualStrings("b3", rows[0].latest.?);
    try expectEqualStrings("b2", rows[0].priciest.?);
    try expectEqualStrings("b4", rows[1].latest.?);
    try expectEqualStrings("b4", rows[1].priciest.?);
    try expectEqual(null, rows[2].latest);
    try expectEqual(null, rows[2].priciest);
}

// one-of-many.test.ts:103 where 在取之前过滤，不是把取到的那条再筛掉
test "where 在取之前过滤" {
    var env = try open();
    defer env.deinit();
    const rows = try chain.from(Author).orderBy(.{a.id}).select(struct { t: ?[]const u8 }, .{ .t = a.latest_published().title }).toList(env.db, env.arena());
    var got: [3]?[]const u8 = undefined;
    for (rows, &got) |r, *g| g.* = r.t;
    try expectTitles(&.{ "b2", "b4", null }, &got);
}

// one-of-many.test.ts:113 能放进条件、排序，也能接着导航
test "能放进条件、排序，也能接着导航" {
    var env = try open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const Name = struct { name: []const u8 };
    const rich = try chain.from(Author).where(.{a.priciest_book().price.ge(50)}).select(Name, .{}).toList(db, arena);
    try expectEqual(1, rich.len);
    try expectEqualStrings("ann", rich[0].name);
    const sorted = try chain.from(Author).where(.{a.books().any(.{})}).orderBy(.{a.latest_book().year.desc()}).select(Name, .{}).toList(db, arena);
    try expectEqual(2, sorted.len);
    try expectEqualStrings("ann", sorted[0].name);
    try expectEqualStrings("ben", sorted[1].name);
    const Floor = struct { floor: ?i32 };
    const floors = try chain.from(Author).where(.{a.id.eq(1)}).select(Floor, .{ .floor = a.priciest_book().lowest_shelf().floor }).toList(db, arena);
    try expectEqual(1, floors.len);
    try expectEqual(null, floors[0].floor);
    const b = refs.book;
    const lowest = try chain.from(Book).where(.{b.id.eq(1)}).select(Floor, .{ .floor = b.lowest_shelf().floor }).toList(db, arena);
    try expectEqual(1, lowest[0].floor.?);
}

// one-of-many.test.ts:142 include 带出整行，一条语句，不把父行乘出好几倍
test "整行嵌套对象：一条语句，不把父行乘出好几倍" {
    var env = try open();
    defer env.deinit();
    const q = chain.from(Author).orderBy(.{a.id}).select(struct { name: []const u8, latest_book: ?struct { title: []const u8, year: i32 } }, .{});
    const rows = try q.toList(env.db, env.arena());
    try expectEqual(3, rows.len);
    try expectEqualStrings("b3", rows[0].latest_book.?.title);
    try expectEqual(null, rows[2].latest_book);
    const st = try q.render(.postgres, env.arena());
    try expect(std.mem.find(u8, st.sql, "LEFT JOIN (SELECT t2.*, ROW_NUMBER() OVER (PARTITION BY t2.author_id ORDER BY t2.year DESC, t2.id) AS eq_rn FROM t_book t2) t1") != null);
    try expect(std.mem.find(u8, st.sql, "t1.eq_rn = 1") != null);
}

// one-of-many.test.ts:157 排序相同时按主键定下一条；已按主键排序时不重复写这一列
test "排序相同时按主键定下一条；已按主键排时不重复写" {
    var env = try open();
    defer env.deinit();
    const arena = env.arena();
    const T = struct { t: ?[]const u8 };
    const tie = try chain.from(Author).select(T, .{ .t = a.latest_book().title }).render(.postgres, arena);
    try expect(std.mem.find(u8, tie.sql, "ORDER BY t2.year DESC, t2.id)") != null);
    const by_id = chain.from(Author).select(T, .{ .t = a.newest_row().title });
    try expect(std.mem.find(u8, (try by_id.render(.postgres, arena)).sql, "ORDER BY t2.id DESC)") != null);
    const rows = try by_id.orderBy(.{a.id}).toList(env.db, arena);
    var got: [3]?[]const u8 = undefined;
    for (rows, &got) |r, *g| g.* = r.t;
    try expectTitles(&.{ "b3", "b5", null }, &got);
}
