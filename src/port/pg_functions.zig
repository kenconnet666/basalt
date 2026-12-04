//! 移植自 easy-query-ts `packages/pg/test/functions.test.ts` 和 `pglite-types.test.ts`（提交 817d60b）：
//! PG 的 jsonb 键函数、自己写的函数、分组键里带参数。批量更新的 CASE 类型在 P4。
//! 另有 `pg/test/live.test.ts` 的 Pg.* 函数（jsonb 的包含 / JSONPath、数组、全文检索）；同一个用例里的 DISTINCT ON、锁的强度
//! 已在 queries.zig、transactions.zig 里。
//! 和原版的不同：自己写的函数是原生 SQL 片段 `chain.sql(T, "left({}, 1)", .{x})`（只做 PG，没有「别的方言报不支持」）；
//! jsonb 的键没给是编译错误。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const i = refs.fn_item;

fn items() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    try env.exec("INSERT INTO t_fn_item VALUES (1, 'alpha', '{\"a\": 1, \"b\": 2}'), (2, 'beta', '{\"b\": 2}'), (3, 'gamma', '{\"c\": 3}')");
    return env;
}

fn ids(env: *fixture.Env, cond: anytype) ![]const i32 {
    const rows = try chain.from(fixture.FnItem).where(.{cond}).orderBy(.{i.id}).select(struct { id: i32 }, .{}).toList(env.db, env.arena());
    const out = try env.arena().alloc(i32, rows.len);
    for (out, rows) |*o, r| o.* = r.id;
    return out;
}

// functions.test.ts:51 hasAnyKey：至少有一个
test "jsonb 的 hasAnyKey：至少有一个键" {
    var env = try items();
    defer env.deinit();
    try std.testing.expectEqualSlices(i32, &.{ 1, 3 }, try ids(&env, chain.pg.jsonb(i.attrs).hasAnyKey(.{ "a", "c" })));
}

// functions.test.ts:55 hasAllKeys：全都有
test "jsonb 的 hasAllKeys：这些键都有" {
    var env = try items();
    defer env.deinit();
    try std.testing.expectEqualSlices(i32, &.{1}, try ids(&env, chain.pg.jsonb(i.attrs).hasAllKeys(.{ "a", "b" })));
    try std.testing.expectEqualSlices(i32, &.{ 1, 2 }, try ids(&env, chain.pg.jsonb(i.attrs).hasKey("b")));
}

// live.test.ts:138 jsonb, arrays and full-text search
test "Pg.* 函数：jsonb 的包含和 JSONPath、数组、全文检索" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const u = refs.user;
    const User = fixture.User;
    try expectEqual(1, try chain.from(User).where(.{chain.pg.jsonb(u.attrs).contains("{\"tags\":[\"vip\"]}")}).count(db, arena));
    try expectEqual(3, try chain.from(User).where(.{chain.pg.jsonb(u.attrs).hasKey("tags")}).count(db, arena));
    // JSONPath：过滤表达式、谓词
    try expectEqual(1, try chain.from(User).where(.{chain.pg.jsonb(u.attrs).pathExists("$.tags[*] ? (@ == \"vip\")")}).count(db, arena));
    try expectEqual(2, try chain.from(User).where(.{chain.pg.jsonb(u.attrs).pathMatch("$.tags.size() == 0")}).count(db, arena));
    const tags = chain.sql([]const u8, "ARRAY['a', 'b']", .{});
    try expectEqual(3, try chain.from(User).where(.{ chain.pg.array(tags).hasAll(.{ "a", "b" }), chain.pg.array(tags).length().eq(2) }).count(db, arena));
    try expectEqual(0, try chain.from(User).where(.{chain.pg.array(tags).hasAny(.{"z"})}).count(db, arena));
    const p = refs.post;
    const hits = try chain.from(fixture.Post).where(.{chain.pg.fulltext(p.title).matches("tips")}).select(struct { title: []const u8, rank: ?f64 }, .{ .rank = chain.pg.fulltext(p.title).rank("tips") }).toList(db, arena);
    try expectEqual(1, hits.len);
    try expectEqualStrings("orm tips", hits[0].title);
    try std.testing.expect(hits[0].rank.? > 0);
}

// functions.test.ts:73 登记过的方言能用，别的方言渲染时报不支持
test "自己写的函数：原生 SQL 片段" {
    var env = try items();
    defer env.deinit();
    const rows = try chain.from(fixture.FnItem).orderBy(.{i.id}).select(struct { initial: []const u8 }, .{ .initial = chain.sql([]const u8, "left({}, 1)", .{i.name}) }).toList(env.db, env.arena());
    for ([_][]const u8{ "a", "b", "g" }, rows) |e, r| try expectEqualStrings(e, r.initial);
}

fn stockItems() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    const rows = [_]fixture.Item{
        .{ .id = 1, .name = "item1", .price = try orm.Decimal(10, 2).parse("1.50"), .stock = 10, .day = try orm.Date.parse("2026-01-01"), .at = try orm.DateTime.parse("2026-01-01T00:00:00Z") },
        .{ .id = 2, .name = "item2", .price = try orm.Decimal(10, 2).parse("1.50"), .stock = 20, .day = try orm.Date.parse("2026-01-01"), .at = try orm.DateTime.parse("2026-01-01T00:00:00Z") },
        .{ .id = 3, .name = "item3", .price = try orm.Decimal(10, 2).parse("1.50"), .stock = 30, .day = try orm.Date.parse("2026-01-01"), .at = try orm.DateTime.parse("2026-01-01T00:00:00Z") },
    };
    _ = try chain.insert(fixture.Item).values(@as([]const fixture.Item, &rows)).execute(env.db, env.arena());
    return env;
}

// pglite-types.test.ts:37 batch：小数、日期、时间列的 CASE 分支按列的类型转换
test "批量更新：小数、日期、时刻列按列的类型转换" {
    var env = try stockItems();
    defer env.deinit();
    const arena = env.arena();
    const it = refs.item;
    const rows = try chain.from(fixture.Item).where(.{it.id.in(.{ 1, 2 })}).orderBy(.{it.id}).toList(env.db, arena);
    for (rows) |*r| {
        r.price = try @TypeOf(r.price).parse("9.99");
        r.day = try orm.Date.parse("2026-02-02");
        r.at = try orm.DateTime.parse("2026-02-02T00:00:00Z");
    }
    try expectEqual(2, try chain.update(fixture.Item).entities(rows).batch().execute(env.db, arena));
    const row = (try chain.from(fixture.Item).find(env.db, arena, @as(i32, 1))).?;
    try expectEqualStrings("9.99", try arena.print("{f}", .{row.price}));
    try expectEqualStrings("2026-02-02", try arena.print("{f}", .{row.day}));
    try expectEqualStrings("2026-02-02T00:00:00.000Z", try arena.print("{f}", .{row.at}));
}

// pglite-types.test.ts:61 GROUP BY 带参数的表达式：键选出来了就按序号分组
test "分组键里有参数时按序号分组、排序" {
    var env = try stockItems();
    defer env.deinit();
    const it = refs.item;
    const level = chain.caseWhen(.{.{ it.stock.ge(20), "high" }}, "low");
    const q = chain.from(fixture.Item).groupBy(.{level}).orderBy(.{level}).select(struct { level: []const u8, items: i64 }, .{ .level = level, .items = chain.count() });
    const st = try q.render(.postgres, env.arena());
    try std.testing.expect(std.mem.find(u8, st.sql, "GROUP BY 1 ORDER BY 1") != null);
    const rows = try q.toList(env.db, env.arena());
    try expectEqual(2, rows.len);
    try expectEqualStrings("high", rows[0].level);
    try expectEqual(2, rows[0].items);
    try expectEqualStrings("low", rows[1].level);
    try expectEqual(1, rows[1].items);
}

// pglite-types.test.ts:74 键里没有参数时照常写表达式
test "分组键里没有参数时照常写表达式" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const it = refs.item;
    const st = try chain.from(fixture.Item).groupBy(.{it.name}).select(struct { name: []const u8, items: i64 }, .{ .items = chain.count() }).render(.postgres, arena_state.allocator());
    try std.testing.expect(std.mem.find(u8, st.sql, "GROUP BY t0.name") != null);
}
