//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 subqueries, derived tables, unions and CTEs 组，
//! 和 `packages/test/test/relations.test.ts` 的 subqueries: SQL text（提交 817d60b）。派生表、union、CTE 后做。
//! 和原版的不同：`u.posts.orderBy(…).at(i).title` 写成列上的 `up.title.nth(u.posts().orderBy(…), i)`（标量子查询，ZLS 补全得出）；只数一部分写在导航的 where 里
//! （groupJoin 上是 countWhere）；子查询不是只选一列、导航上 limit 之后再 count 是编译错误（src/compile_errors.zig）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const User = fixture.User;
const Post = fixture.Post;
const Amount = fixture.Amount;
const u = refs.user;
const p = refs.post;
const Name = struct { name: []const u8 };

fn expectNames(expected: []const []const u8, rows: anytype) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.name);
}

const Stats = struct { name: []const u8, posts: i64, orm: i64, total: ?Amount, avg: ?f64 };

fn sameStats(a: []const Stats, b: []const Stats) !void {
    try expectEqual(a.len, b.len);
    for (a, b) |x, y| {
        try expectEqualStrings(x.name, y.name);
        try expectEqual(x.posts, y.posts);
        try expectEqual(x.orm, y.orm);
        try expectEqual(x.total == null, y.total == null);
        if (x.total) |t| try expect(t.eql(y.total.?));
        try expectEqual(x.avg == null, y.avg == null);
    }
}

// suite.ts:3092 groupJoin: aggregates over a grouped LEFT JOIN match the correlated subqueries
test "groupJoin：分组 LEFT JOIN 上的聚合和关联子查询一致" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const up = u.posts().it;
    const grouped = try chain.from(User).orderBy(.{u.id}).select(Stats, .{
        .posts = u.posts().groupJoin().count(),
        .orm = u.posts().groupJoin().countWhere(.{up.title.startsWith("orm")}),
        .total = u.posts().groupJoin().sum(up.amount),
        .avg = u.posts().groupJoin().avg(up.amount),
    }).toList(db, arena);
    const correlated = try chain.from(User).orderBy(.{u.id}).select(Stats, .{
        .posts = u.posts().count(),
        .orm = u.posts().where(.{up.title.startsWith("orm")}).count(),
        .total = u.posts().sum(up.amount),
        .avg = u.posts().avg(up.amount),
    }).toList(db, arena);
    try sameStats(correlated, grouped);
    try expectNames(&.{ "alice", "bob", "carol" }, grouped);
    for ([_][2]i64{ .{ 2, 1 }, .{ 2, 1 }, .{ 0, 0 } }, grouped) |e, r| {
        try expectEqual(e[0], r.posts);
        try expectEqual(e[1], r.orm);
    }
    try expect(grouped[0].total.?.eql(try Amount.parse("2010.5")));
    try expect(grouped[1].total.?.eql(try Amount.parse("4.25")));
    try expectEqual(null, grouped[2].total);
}

// suite.ts:3122 implicit subqueries: all, at(i), countDistinct (official sub-query/README)
test "隐式子查询：all、第 i 条（nth）、countDistinct" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const up = u.posts().it;
    // 每篇都大于 2 元的人（carol 没有帖子，也算满足）
    try expectNames(&.{ "alice", "carol" }, try chain.from(User).where(.{u.posts().all(.{up.amount.gt("2")})}).orderBy(.{u.id}).select(Name, .{}).toList(db, arena));
    const rows = try chain.from(User).orderBy(.{u.id}).select(struct { latest: ?[]const u8, second: ?[]const u8, users: i64 }, .{
        .latest = up.title.nth(u.posts().orderBy(.{up.id.desc()}), 0),
        .second = up.title.nth(u.posts().orderBy(.{up.id}), 1),
        .users = u.posts().countDistinct(up.user_id),
    }).toList(db, arena);
    try expectEqualStrings("sql 100%", rows[0].latest.?);
    try expectEqualStrings("sql 100%", rows[0].second.?);
    try expectEqual(1, rows[0].users);
    try expectEqualStrings("hello", rows[1].latest.?);
    try expectEqualStrings("hello", rows[1].second.?);
    try expectEqual(1, rows[1].users);
    try expectEqual(null, rows[2].latest);
    try expectEqual(null, rows[2].second);
    try expectEqual(0, rows[2].users);
    try expectNames(&.{ "alice", "bob" }, try chain.from(User).where(.{up.title.nth(u.posts().orderBy(.{up.id}), 0).startsWith("orm")}).orderBy(.{u.id}).select(Name, .{}).toList(db, arena));
}

// suite.ts:3167 oneOfMany: a to-many navigation picks one row and reads like a to-one
test "oneOfMany：对多导航取一条，像对一一样读" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const rows = try chain.from(User).orderBy(.{u.id}).select(struct { name: []const u8, latest: ?[]const u8 }, .{ .latest = u.latest_post().title }).toList(db, arena);
    try expectNames(&.{ "alice", "bob", "carol" }, rows);
    try expectEqualStrings("sql 100%", rows[0].latest.?);
    try expectEqualStrings("hello", rows[1].latest.?);
    try expectEqual(null, rows[2].latest);
    try expectNames(&.{"bob"}, try chain.from(User).where(.{u.latest_post().title.eq("hello")}).select(Name, .{}).toList(db, arena));
    const included = try chain.from(User).orderBy(.{u.id}).select(struct { name: []const u8, latest_post: ?struct { title: []const u8 } }, .{}).toList(db, arena);
    try expectEqualStrings("sql 100%", included[0].latest_post.?.title);
    try expectEqual(null, included[2].latest_post);
}

// suite.ts:3194 uses a subquery in in(...) and as a scalar
test "子查询放在 in(...) 里和当标量" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const q = chain.from(User).orderBy(.{u.id}).select(Name, .{});
    const authors = chain.from(Post).select(struct { user_id: i64 }, .{});
    // 有帖子的用户 / 没有帖子的用户 / 有大额帖子的用户
    try expectNames(&.{ "alice", "bob" }, try q.where(.{u.id.in(authors)}).toList(db, arena));
    try expectNames(&.{"carol"}, try q.where(.{u.id.notIn(authors)}).toList(db, arena));
    try expectNames(&.{"alice"}, try q.where(.{u.id.in(authors.where(.{p.amount.gt("100")}))}).toList(db, arena));
    // 标量子查询：金额高于平均值（503.6875）的帖子只有 2000.00 那篇
    const average = chain.from(Post).select(struct { avg: ?f64 }, .{ .avg = p.amount.avg() });
    const big = try chain.from(Post).where(.{p.amount.gt(average)}).select(struct { id: i64 }, .{}).toList(db, arena);
    try expectEqual(1, big.len);
    try expectEqual(2, big[0].id);
}

// relations.test.ts:81 renders in(subquery), unions and CTEs in text order so bound parameters line up
test "in(子查询) 的 SQL 文字，参数按文字顺序" {
    const sub = chain.from(Post).where(.{p.title.eq("x")}).select(struct { user_id: i64 }, .{});
    try fixture.expectSql(chain.from(User).where(.{u.id.in(sub)}).select(Name, .{}), .{},
        "SELECT t0.name AS name FROM t_user t0 WHERE t0.id IN (SELECT t0.user_id AS user_id FROM t_post t0 WHERE t0.title = $1)", &.{.{ .text = "x" }});
    // 外层的参数在子查询前后都有：序号按文字顺序
    try fixture.expectSql(chain.from(User).where(.{ u.name.ne("z"), u.id.in(sub), u.age.gt(1) }).select(Name, .{}), .{},
        "SELECT t0.name AS name FROM t_user t0 WHERE t0.name <> $1 AND t0.id IN (SELECT t0.user_id AS user_id FROM t_post t0 WHERE t0.title = $2) AND t0.age > $3", &.{ .{ .text = "z" }, .{ .text = "x" }, .{ .int = 1 } });
}
