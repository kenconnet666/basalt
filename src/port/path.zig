//! 移植自 easy-query-ts `packages/test/test/path.test.ts`（提交 817d60b）：跨导航的直达关系（Java 版的 directMapping）。
//! 和原版的不同：`orm.pathMany` / `orm.pathOne` 写在实体上（原版 r.path / r.pathOne），用的是 fixture 里的同一组关系；
//! 定义时的核对（导航名、终点、种类）是编译错误（src/compile_errors.zig）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// path.test.ts:59 一对多的直达关系：count、any、toList 与普通导航一样用
test "一对多的直达关系：count、any、toList 与普通导航一样用" {
    var env = try fixture.withRoles();
    defer env.deinit();
    const c = refs.company;
    const cp = c.posts().it;
    const Title = struct { title: []const u8 };
    const rows = try chain.from(fixture.Company).orderBy(.{c.id}).select(struct { name: []const u8, posts: i64, big: i64, comments: i64, titles: []const Title, latest: ?Title }, .{
        .posts = c.posts().count(),
        .big = c.posts().where(.{cp.amount.gt("1000")}).count(),
        .comments = c.comments().count(),
        .titles = c.posts().orderBy(.{cp.id}).toList(.{}),
        .latest = c.posts().orderBy(.{cp.id.desc()}).first(.{}),
    }).toList(env.db, env.arena());
    try expectEqual(2, rows.len);
    try expectEqualStrings("acme", rows[0].name);
    try expectEqual(4, rows[0].posts);
    try expectEqual(1, rows[0].big);
    try expectEqual(2, rows[0].comments);
    for ([_][]const u8{ "orm tips", "sql 100%", "orm_v2", "hello" }, rows[0].titles) |e, t| try expectEqualStrings(e, t.title);
    try expectEqualStrings("hello", rows[0].latest.?.title);
    try expectEqual(0, rows[1].posts);
    try expectEqual(0, rows[1].comments);
    try expectEqual(0, rows[1].titles.len);
    try expectEqual(null, rows[1].latest);
    // any 和普通导航一样
    const big = try chain.from(fixture.Company).where(.{c.posts().any(.{cp.amount.gt("1000")})}).select(struct { name: []const u8 }, .{}).toList(env.db, env.arena());
    try expectEqual(1, big.len);
}

// path.test.ts:85 经几条路径到达同一个目标只算一次
test "经几条路径到达同一个目标只算一次" {
    var env = try fixture.withRoles();
    defer env.deinit();
    const u = refs.user;
    const pr = u.peers().it;
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, peers: i64, names: []const struct { name: []const u8 } }, .{
        .peers = u.peers().count(),
        .names = u.peers().orderBy(.{pr.id}).toList(.{}),
    }).toList(env.db, env.arena());
    // alice 经 admin、dev 两个角色都到自己：只算一次
    for ([_]i64{ 2, 2, 0 }, rows) |n, r| try expectEqual(n, r.peers);
    try expectEqual(2, rows[0].names.len);
    try expectEqualStrings("alice", rows[0].names[0].name);
    try expectEqualStrings("bob", rows[0].names[1].name);
}

// path.test.ts:102 多对一的直达关系等同于一段段访问导航，共用同样的 JOIN
test "多对一的直达关系等同于一段段访问导航，共用同样的 JOIN" {
    var env = try fixture.withRoles();
    defer env.deinit();
    const p = refs.post;
    const q = chain.from(fixture.Post).orderBy(.{p.id}).select(struct { title: []const u8, company: ?[]const u8, again: ?[]const u8 }, .{
        .company = p.company().name,
        .again = p.user().company().name,
    });
    const st = try q.render(.postgres, env.arena());
    try expectEqual(2, std.mem.count(u8, st.sql, "LEFT JOIN"));
    const rows = try q.toList(env.db, env.arena());
    try expectEqualStrings("orm tips", rows[0].title);
    try expectEqualStrings("acme", rows[0].company.?);
    try expectEqualStrings("acme", rows[0].again.?);
}
