//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 subqueries, derived tables, unions and CTEs 组，
//! 和 `packages/test/test/relations.test.ts` 的 subqueries: SQL text（提交 817d60b）。
//! 派生表、union、CTE 的行是 fixture 里的派生实体（`pub const derived = "名字";`，refgen 给它们生成列的引用）：
//! 原版 `asTable()` 推出的合成实体、`db.with('big', q)` / `db.entity('big')` 在这边是声明的类型和 `refs.big`。
//! CTE 写在查询上（`.with(q)`），不在执行器上；后一个 CTE 的查询自己 with 前一个，提到外面时排在前面。
//! union 是关键字，写 `union_`；两边选同一个结果类型，列自然对齐，「列不一样」「成员带排序」是编译错误（compile_errors.zig）。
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

fn expectIds(expected: []const i64, rows: anytype) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqual(e, r.id);
}

// suite.ts:3254 filters on window results through a derived table (QUALIFY)
test "派生表：按窗口函数的结果过滤（QUALIFY）" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const t = refs.top_post;
    const top = chain.from(Post).select(fixture.TopPost, .{ .rn = chain.rowNumber().over(.{p.user_id}, .{p.amount.desc()}) }).asTable();
    // 每个用户金额最高的一篇：alice 的 2000.00（id 2）、bob 的 3.00（id 4）
    try expectIds(&.{ 2, 4 }, try top.where(.{t.rn.eq(1)}).orderBy(.{t.id}).toList(db, arena));
    try expectEqual(2, try top.where(.{t.rn.eq(1)}).count(db, arena));
    try expectIds(&.{4}, (try top.orderBy(.{t.id}).toPage(db, arena, 2, 3)).rows);
    // 条件在外层：先编号再过滤
    try fixture.expectSql(top.where(.{t.rn.eq(1)}), .{}, "SELECT t0.id, t0.user_id, t0.rn FROM (SELECT t0.id AS id, t0.user_id AS user_id, ROW_NUMBER() OVER (PARTITION BY t0.user_id ORDER BY t0.amount DESC) AS rn FROM t_post t0) t0 WHERE t0.rn = $1", &.{.{ .int = 1 }});
    // 先限制再排序：派生表里的 limit 在外层 orderBy 之前生效
    const pi = refs.post_id;
    try expectIds(&.{ 2, 1 }, try chain.from(Post).orderBy(.{p.id}).limit(2).select(fixture.PostId, .{}).asTable().orderBy(.{pi.id.desc()}).toList(db, arena));
}

// suite.ts:3294 unions and unionAlls queries, aligning columns by name
test "UNION / UNION ALL：列按结果类型的字段对齐" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const na = refs.name_age;
    const adults = chain.from(User).where(.{u.age.gt(20)}).select(fixture.NameAge, .{});
    const minors = chain.from(User).where(.{u.age.lt(20)}).select(fixture.NameAge, .{});
    const both = adults.union_(minors);
    const rows = try both.orderBy(.{na.name.asc()}).toList(db, arena);
    try expectNames(&.{ "alice", "carol" }, rows);
    try expectEqual(30, rows[0].age.?);
    try expectEqual(17, rows[1].age.?);
    try expectEqual(2, try both.count(db, arena));
    // UNION 去重，UNION ALL 保留重复
    try expectEqual(1, try adults.union_(adults).count(db, arena));
    try expectEqual(2, try adults.unionAll(adults).count(db, arena));
    // 三个查询接着并（alice、carol、alice），排序后跳过第一行再取两行
    const three = adults.unionAll(minors).unionAll(adults);
    try expectNames(&.{ "alice", "carol" }, try three.orderBy(.{na.name.asc()}).limit(2).offset(1).toList(db, arena));
    // 接着并的展平成一串
    try fixture.expectSql(three, .{}, "SELECT t0.name, t0.age FROM (SELECT t0.name AS name, t0.age AS age FROM t_user t0 WHERE t0.age > $1 UNION ALL SELECT t0.name AS name, t0.age AS age FROM t_user t0 WHERE t0.age < $2 UNION ALL SELECT t0.name AS name, t0.age AS age FROM t_user t0 WHERE t0.age > $3) t0", &.{ .{ .int = 20 }, .{ .int = 20 }, .{ .int = 20 } });
}

// suite.ts:3349 registers CTEs and joins them with real entities, chaining one on another
test "CTE：和实体 join，后一个建在前一个上" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const b = refs.big;
    const big = chain.from(Post).where(.{p.amount.gt("1")}).select(fixture.Big, .{});
    // 第二个 CTE 建立在第一个之上：WITH 里按依赖顺序排好，参数也按出现顺序绑定
    const totals = chain.from(fixture.Big).with(big).groupBy(.{b.user_id}).select(fixture.Totals, .{ .total = b.amount.sum() });
    const t = refs.totals.as("t");
    const Row = struct { name: []const u8, total: ?Amount };
    const rows = try chain.from(User).with(totals).innerJoin(t, .{t.user_id.eq(u.id)}).where(.{u.name.ne("nobody")}).orderBy(.{u.id}).select(Row, .{ .total = t.total }).toList(db, arena);
    try expectNames(&.{ "alice", "bob" }, rows);
    try expect(rows[0].total.?.eql(try Amount.parse("2010.5")));
    try expect(rows[1].total.?.eql(try Amount.parse("4.25")));
    // 先 with 前一个也一样（同名的只留一个）
    const again = try chain.from(User).with(big).with(totals).innerJoin(t, .{t.user_id.eq(u.id)}).orderBy(.{u.id}).select(Row, .{ .total = t.total }).toList(db, arena);
    try expectNames(&.{ "alice", "bob" }, again);
    const st = try chain.from(fixture.Totals).with(totals).render(.postgres, arena);
    try expect(std.mem.startsWith(u8, st.sql, "WITH big (user_id, amount) AS ("));
    try expect(std.mem.find(u8, st.sql, "), totals (user_id, total) AS (") != null);
}

// suite.ts:3383 runs recursive CTEs
test "递归 CTE" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const s = refs.seq;
    const c = refs.company;
    // 1 到 5 的序列：锚点是 id = 1 的公司，递归部分每次加 1，到 5 为止
    const anchor = chain.from(fixture.Company).where(.{c.id.eq(1)}).select(fixture.Seq, .{ .n = c.id });
    const step = chain.from(fixture.Seq).where(.{s.n.lt(5)}).select(fixture.Seq, .{ .n = s.n.plus(1) });
    const seq = try chain.from(fixture.Seq).withRecursive(anchor, step).orderBy(.{s.n}).toList(db, arena);
    try expectEqual(5, seq.len);
    for (seq, 1..) |r, i| try expectEqual(@as(i64, @intCast(i)), r.n);
    // 递归结果还能和真实实体 join
    const js = refs.seq.as("s");
    try expectNames(&.{ "acme", "globex" }, try chain.from(fixture.Company).withRecursive(anchor, step).innerJoin(js, .{js.n.eq(c.id)}).orderBy(.{c.id}).select(Name, .{}).toList(db, arena));
    try fixture.expectSql(chain.from(fixture.Seq).withRecursive(anchor, step), .{}, "WITH RECURSIVE seq (n) AS (SELECT t0.id AS n FROM t_company t0 WHERE t0.id = $1 UNION ALL SELECT (t0.n + $2) AS n FROM seq t0 WHERE t0.n < $3) SELECT t0.n FROM seq t0", &.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 5 } });
}

// relations.test.ts:81 renders in(subquery), unions and CTEs in text order so bound parameters line up
test "in(子查询) 和 UNION 的 SQL 文字，参数按文字顺序" {
    const sub = chain.from(Post).where(.{p.title.eq("x")}).select(struct { user_id: i64 }, .{});
    try fixture.expectSql(chain.from(User).where(.{u.id.in(sub)}).select(Name, .{}), .{},
        "SELECT t0.name AS name FROM t_user t0 WHERE t0.id IN (SELECT t0.user_id AS user_id FROM t_post t0 WHERE t0.title = $1)", &.{.{ .text = "x" }});
    // 外层的参数在子查询前后都有：序号按文字顺序
    try fixture.expectSql(chain.from(User).where(.{ u.name.ne("z"), u.id.in(sub), u.age.gt(1) }).select(Name, .{}), .{},
        "SELECT t0.name AS name FROM t_user t0 WHERE t0.name <> $1 AND t0.id IN (SELECT t0.user_id AS user_id FROM t_post t0 WHERE t0.title = $2) AND t0.age > $3", &.{ .{ .text = "z" }, .{ .text = "x" }, .{ .int = 1 } });
    // UNION 的成员在前，外层的条件在后（子查询是 UNION 时不推进去）
    const nr = refs.name_row;
    const a = chain.from(User).where(.{u.name.eq("a")}).select(fixture.NameRow, .{});
    const b = chain.from(User).where(.{u.name.eq("b")}).select(fixture.NameRow, .{});
    try fixture.expectSql(a.unionAll(b).where(.{nr.name.ne("z")}), .{},
        "SELECT t0.name FROM (SELECT t0.name AS name FROM t_user t0 WHERE t0.name = $1 UNION ALL SELECT t0.name AS name FROM t_user t0 WHERE t0.name = $2) t0 WHERE t0.name <> $3", &.{ .{ .text = "a" }, .{ .text = "b" }, .{ .text = "z" } });
}
