//! 移植自 easy-query-ts `packages/test/test/group-join.test.ts`（提交 817d60b）：聚合改成分组 join（Java 版的 subQueryToGroupJoin）。
//! 和原版的不同：只数一部分是 `groupJoin().countWhere(.{…})`（PG 的 FILTER），原版是 count(条件)。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const User = fixture.User;
const Amount = fixture.Amount;
const u = refs.user;

// group-join.test.ts:10 同一个导航上的几个聚合共用一个分组 join，结果与关联子查询一致
test "同一个导航上的几个聚合共用一个分组 join，结果与关联子查询一致" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const up = u.posts().it;
    const Row = struct { name: []const u8, posts: i64, orm: i64, total: ?Amount, top: ?Amount };
    const grouped = chain.from(User).orderBy(.{u.id}).select(Row, .{
        .posts = u.posts().groupJoin().count(),
        .orm = u.posts().groupJoin().countWhere(.{up.title.startsWith("orm")}),
        .total = u.posts().groupJoin().sum(up.amount),
        .top = u.posts().groupJoin().max(up.amount),
    });
    const st = try grouped.render(.postgres, arena);
    try expectEqual(1, std.mem.count(u8, st.sql, "LEFT JOIN (SELECT"));
    try expect(std.mem.find(u8, st.sql, "GROUP BY t2.user_id) t1 ON t1.g0 = t0.id") != null);
    try expect(std.mem.find(u8, st.sql, "(SELECT COUNT") == null);
    const correlated = try chain.from(User).orderBy(.{u.id}).select(Row, .{
        .posts = u.posts().count(),
        .orm = u.posts().where(.{up.title.startsWith("orm")}).count(),
        .total = u.posts().sum(up.amount),
        .top = u.posts().max(up.amount),
    }).toList(db, arena);
    const rows = try grouped.toList(db, arena);
    try expectEqual(correlated.len, rows.len);
    for (correlated, rows) |c, r| {
        try expectEqualStrings(c.name, r.name);
        try expectEqual(c.posts, r.posts);
        try expectEqual(c.orm, r.orm);
        try expectEqual(c.total == null, r.total == null);
        if (c.total) |t| try expect(t.eql(r.total.?));
        if (c.top) |t| try expect(t.eql(r.top.?));
    }
    const carol = rows[2];
    try expectEqual(0, carol.posts);
    try expectEqual(0, carol.orm);
    try expectEqual(null, carol.total);
    try expectEqual(null, carol.top);
}

// group-join.test.ts:40 导航的 where 进分组的语句；where、orderBy 里也能用
test "导航的 where 进分组的语句；where、orderBy 里也能用" {
    var env = try fixture.seeded();
    defer env.deinit();
    const up = u.posts().it;
    const rows = try chain.from(User)
        .where(.{u.posts().groupJoin().count().ge(1)})
        .orderBy(.{u.posts().where(.{up.amount.gt("2")}).groupJoin().count().desc()})
        .select(struct { name: []const u8, big: i64 }, .{ .big = u.posts().where(.{up.amount.gt("2")}).groupJoin().count() })
        .toList(env.db, env.arena());
    try expectEqual(2, rows.len);
    try expectEqualStrings("alice", rows[0].name);
    try expectEqual(2, rows[0].big);
    try expectEqualStrings("bob", rows[1].name);
    try expectEqual(1, rows[1].big);
}
