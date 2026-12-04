//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 root aggregates 组（提交 817d60b）和
//! `packages/test/test/sqlite.sql.test.ts` 的「聚合时不写排序」。小数运算在 P5，按参数上限拆 insert 在 P4。
//! 和原版的不同：带 limit 的聚合是 error.AggregateWithLimit。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Amount = fixture.Amount;
const Post = fixture.Post;
const p = refs.post;

// suite.ts:4036 inserts many rows, splitting them into statements below the parameter limit
test "插入 12000 行：达到 bulk_rows 行时是一条 UNNEST，没有参数个数的上限" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const Row = struct { user_id: i64, title: []const u8, amount: []const u8 };
    const rows = try arena.alloc(Row, 12000);
    for (rows, 0..) |*r, i| r.* = .{ .user_id = 1, .title = try arena.print("bulk {d}", .{i}), .amount = "1.00" };
    var rec: fixture.Recorder = .{ .db = env.db };
    try expectEqual(12000, try chain.insert(Post).values(@as([]const Row, rows)).execute(&rec, arena));
    try expectEqual(1, rec.statements.items.len);
    try expectEqual(3, rec.params.items[0].len);
    try expectEqual(12000, try chain.from(Post).where(.{p.title.startsWith("bulk ")}).count(env.db, arena));
}

// suite.ts:3955 aggregates a whole query without groupBy
test "整个查询的聚合：和、最大、最小、平均、不同值的个数，条件照常生效" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const all = chain.from(Post);
    try expect((try all.sum(db, arena, p.amount)).?.eql(try Amount.parse("2014.75")));
    try expect((try all.max(db, arena, p.amount)).?.eql(Amount.fromInt(2000)));
    try expect((try all.min(db, arena, p.amount)).?.eql(try Amount.parse("1.25")));
    try std.testing.expectApproxEqAbs(2014.75 / 4.0, (try all.avg(db, arena, p.amount)).?, 1e-9);
    try expectEqual(2, try all.countDistinct(db, arena, p.user_id));
    // where 条件照常生效；排序被丢掉，不会让 PG 报「ORDER BY 不在聚合里」
    try expect((try chain.from(Post).where(.{p.user_id.eq(2)}).orderBy(.{p.id}).sum(db, arena, p.amount)).?.eql(try Amount.parse("4.25")));
    try expectEqual(47, try chain.from(fixture.User).sum(db, arena, refs.user.age));
}

// suite.ts:3977 returns null for aggregates over no rows
test "没有行时聚合是 null（不同值的个数是 0）" {
    var env = try fixture.seeded();
    defer env.deinit();
    const none = chain.from(Post).where(.{p.user_id.eq(999)});
    try expectEqual(null, try none.sum(env.db, env.arena(), p.amount));
    try expectEqual(null, try none.max(env.db, env.arena(), p.amount));
    try expectEqual(0, try none.countDistinct(env.db, env.arena(), p.user_id));
}

// suite.ts:3985 refuses aggregates combined with limit
test "带 limit 的聚合拒绝执行" {
    var env = try fixture.seeded();
    defer env.deinit();
    try std.testing.expectError(error.AggregateWithLimit, chain.from(Post).limit(2).sum(env.db, env.arena(), p.amount));
}

// sqlite.sql.test.ts:198 drops ordering when aggregating the whole query
test "整个查询聚合时不写排序" {
    var env = try fixture.seeded();
    defer env.deinit();
    var rec: fixture.Recorder = .{ .db = env.db };
    _ = try chain.from(Post).orderBy(.{p.id}).sum(&rec, env.arena(), p.amount);
    try std.testing.expectEqualStrings("SELECT SUM(t0.amount) AS v FROM t_post t0", rec.statements.items[0]);
}
