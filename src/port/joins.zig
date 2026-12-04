//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 explicit joins 组（提交 817d60b）。
//! 根查询的 sum 在 P2。join 派生表写成 `.leftJoin(s.of(q), …)`：s 是派生实体带别名的引用，q 选出它。
//! 整行：原版没写 select 时按实体名分组，这边声明结果类型 `struct { user: User, post: ?Post }`，映射给表的引用。
//! 和原版的不同：引用先取别名（`refs.post.as("p")`）再 join；结果类型是声明的，「同一个实体 join 两次却没写 select」
//! 在这边不会发生（没写 select 时结果就是根实体）；join 写在 select 之后也可以（记在类型里，和顺序无关）；
//! join 没有条件是编译错误（compile_errors.zig 的「join 没有 ON」）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const User = fixture.User;
const u = refs.user;
const jp = refs.post.as("p");
const jc = refs.comment.as("c");

// suite.ts:3677 inner joins two tables and selects from both
test "内连接两张表，两边的列都能选" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(User).innerJoin(jp, .{jp.user_id.eq(u.id)}).orderBy(.{jp.id}).select(struct { name: []const u8, title: []const u8 }, .{ .name = u.name, .title = jp.title }).toList(env.db, env.arena());
    const expected = [_][2][]const u8{ .{ "alice", "orm tips" }, .{ "alice", "sql 100%" }, .{ "bob", "orm_v2" }, .{ "bob", "hello" } };
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| {
        try expectEqualStrings(e[0], r.name);
        try expectEqualStrings(e[1], r.title);
    }
}

// suite.ts:3697 left joins and keeps rows without a match
test "左连接保留没匹配上的行" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(User).leftJoin(jp, .{jp.user_id.eq(u.id)}).orderBy(.{ u.id, jp.id }).select(struct { name: []const u8, title: ?[]const u8 }, .{ .name = u.name, .title = jp.title }).toList(env.db, env.arena());
    try expectEqual(5, rows.len);
    try expectEqualStrings("carol", rows[4].name);
    try expectEqual(null, rows[4].title);
}

// suite.ts:3709 returns whole rows grouped by entity name when nothing is selected
test "整行按实体分组；左连接没匹配上时整行是 null" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(User).leftJoin(jp, .{jp.user_id.eq(u.id)}).orderBy(.{ u.id, jp.id }).select(struct { user: User, post: ?fixture.Post }, .{ .user = u, .post = jp }).toList(env.db, env.arena());
    try expectEqualStrings("alice", rows[0].user.name);
    try expectEqualStrings("orm tips", rows[0].post.?.title);
    // left join 没匹配上时整行是 null，而不是一行全是 null 的对象
    try expectEqualStrings("carol", rows[rows.len - 1].user.name);
    try expectEqual(null, rows[rows.len - 1].post);
}

// suite.ts:3723 right joins: keeps every row of the new table, earlier tables become nullable
test "右连接：新表的行都留下，之前的表变成可空" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const jco = refs.company.as("c");
    // globex 没有员工：右连接里照样出现，用户一侧为 null
    const rows = try chain.from(User).rightJoin(jco, .{jco.id.eq(u.company_id)}).orderBy(.{ jco.id, u.id }).select(struct { user: ?[]const u8, company: []const u8 }, .{ .user = u.name, .company = jco.name }).toList(db, arena);
    try expectEqual(3, rows.len);
    for ([_]struct { ?[]const u8, []const u8 }{ .{ "alice", "acme" }, .{ "bob", "acme" }, .{ null, "globex" } }, rows) |e, r| {
        if (e[0]) |n| try expectEqualStrings(n, r.user.?) else try expectEqual(null, r.user);
        try expectEqualStrings(e[1], r.company);
    }
    const whole = try chain.from(User).rightJoin(jco, .{jco.id.eq(u.company_id)}).where(.{jco.name.eq("globex")}).select(struct { user: ?User, company: fixture.Company }, .{ .user = u, .company = jco }).toList(db, arena);
    try expectEqual(1, whole.len);
    try expectEqual(null, whole[0].user);
    try expectEqualStrings("globex", whole[0].company.name);
}

// suite.ts:3748 joins a subquery as a derived table (official sub-query/join-sub-query)
test "join 一个子查询（派生表）" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const p = refs.post;
    const s = refs.post_stats.as("s");
    const stats = chain.from(fixture.Post).groupBy(.{p.user_id}).select(fixture.PostStats, .{ .posts = chain.count(), .top = p.amount.max() });
    const rows = try chain.from(User).leftJoin(s.of(stats), .{s.user_id.eq(u.id)}).orderBy(.{u.id}).select(struct { name: []const u8, posts: i64, top: ?fixture.Amount }, .{ .posts = s.posts.orElse(0), .top = s.top }).toList(db, arena);
    try expectEqual(3, rows.len);
    for ([_]struct { []const u8, i64, ?[]const u8 }{ .{ "alice", 2, "2000" }, .{ "bob", 2, "3" }, .{ "carol", 0, null } }, rows) |e, r| {
        try expectEqualStrings(e[0], r.name);
        try expectEqual(e[1], r.posts);
        if (e[2]) |top| try std.testing.expect(r.top.?.eql(try fixture.Amount.parse(top))) else try expectEqual(null, r.top);
    }
    // 整行：join 进来的派生表映射给结果的字段（原版没写 select 时放在 derived 键下）
    const whole = try chain.from(User).innerJoin(s.of(stats), .{s.user_id.eq(u.id)}).where(.{s.posts.ge(2)}).orderBy(.{u.id}).select(struct { user: User, derived: fixture.PostStats }, .{ .user = u, .derived = s }).toList(db, arena);
    try expectEqual(2, whole.len);
    try expectEqualStrings("alice", whole[0].user.name);
    try expectEqual(2, whole[0].derived.posts);
    try expectEqualStrings("bob", whole[1].user.name);
    try expectEqual(2, whole[1].derived.posts);
}

// suite.ts:3784 cross joins: every pair, conditions in where
test "交叉连接：每一对，条件写在 where" {
    var env = try fixture.seeded();
    defer env.deinit();
    const a = refs.company;
    const b = refs.company.as("b");
    const pairs = try chain.from(fixture.Company).crossJoin(b).where(.{a.id.lt(b.id)}).select(struct { a: []const u8, b: []const u8 }, .{ .a = a.name, .b = b.name }).toList(env.db, env.arena());
    try expectEqual(1, pairs.len);
    try expectEqualStrings("acme", pairs[0].a);
    try expectEqualStrings("globex", pairs[0].b);
}

// suite.ts:3795 joins three tables, filters on joined tables and pages
test "连三张表，条件写在 join 进来的表上，计数和分页" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const q = chain.from(User).innerJoin(jp, .{jp.user_id.eq(u.id)}).innerJoin(jc, .{jc.post_id.eq(jp.id)}).where(.{ u.name.eq("alice"), jc.body.contains("n") }).orderBy(.{jc.id});
    // 'nice' 与 'thanks' 都含 n，都挂在 alice 的第 1 篇帖子上
    const rows = try q.select(struct { title: []const u8, body: []const u8 }, .{ .title = jp.title, .body = jc.body }).toList(db, arena);
    try expectEqual(2, rows.len);
    try expectEqualStrings("nice", rows[0].body);
    try expectEqualStrings("thanks", rows[1].body);
    try expectEqual(2, try q.count(db, arena));
    try expectEqual(2, (try q.select(struct { id: i64 }, .{ .id = u.id }).toPage(db, arena, 1, 1)).total);
}

// suite.ts:3814 uses navigations of a joined table
test "join 进来的表也能导航" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(User).innerJoin(jp, .{jp.user_id.eq(u.id)}).where(.{jp.user().name.eq("bob")}).select(struct { title: []const u8, owner: []const u8 }, .{ .title = jp.title, .owner = jp.user().name }).toList(env.db, env.arena());
    try expectEqual(2, rows.len);
    for (rows) |r| try expectEqualStrings("bob", r.owner);
}

// suite.ts:3829 groups and aggregates across joined tables
test "跨 join 的表分组聚合" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(User).innerJoin(jp, .{jp.user_id.eq(u.id)}).groupBy(.{u.name}).orderBy(.{u.name}).select(struct { name: []const u8, posts: i64, total: ?fixture.Amount }, .{
        .name = u.name,
        .posts = chain.count(),
        .total = jp.amount.sum(),
    }).toList(env.db, env.arena());
    try expectEqual(2, rows.len);
    for ([_]struct { []const u8, i64, []const u8 }{ .{ "alice", 2, "2010.5" }, .{ "bob", 2, "4.25" } }, rows) |e, r| {
        try expectEqualStrings(e[0], r.name);
        try expectEqual(e[1], r.posts);
        try std.testing.expect(r.total.?.eql(try fixture.Amount.parse(e[2])));
    }
}

// suite.ts:3857 joins the same entity twice only when columns are named by select
test "自连接：同一个实体 join 两次" {
    var env = try fixture.seeded();
    defer env.deinit();
    const b = refs.user.as("b");
    const pairs = try chain.from(User).innerJoin(b, .{ b.company_id.eq(u.company_id), b.id.ne(u.id) }).orderBy(.{ u.id, b.id }).select(struct { a: []const u8, b: []const u8 }, .{ .a = u.name, .b = b.name }).toList(env.db, env.arena());
    try expectEqual(2, pairs.len);
    try expectEqualStrings("alice", pairs[0].a);
    try expectEqualStrings("bob", pairs[0].b);
    try expectEqualStrings("bob", pairs[1].a);
    try expectEqualStrings("alice", pairs[1].b);
}
