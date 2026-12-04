//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 queries 组（提交 817d60b）。
//! 和原版的不同：原版的 `like(text)` 是「包含」，这边是 `contains`（`like` 是原样的 LIKE 模式）；
//! `single()` 还没做（P2），用 `first()` 加 `.?`。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const User = fixture.User;
const Post = fixture.Post;
const Company = fixture.Company;
const Comment = fixture.Comment;
const u = refs.user;
const p = refs.post;

const Name = struct { name: []const u8 };

fn expectNames(expected: []const []const u8, rows: []const Name) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.name);
}

// suite.ts:104 reads rows with decoded values
test "读出解码后的值：JSON 列、时刻；查不到是 null" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const alice = (try chain.from(User).where(.{u.name.eq("alice")}).first(db, arena)).?;
    try expectEqual(1, alice.id);
    try expectEqual(1, alice.attrs.tags.len);
    try expectEqualStrings("vip", alice.attrs.tags[0]);
    try expectEqualStrings("2026-01-02T03:04:05.006Z", try arena.print("{f}", .{alice.created_at}));
    try expectEqual(null, try chain.from(User).where(.{u.name.eq("nobody")}).first(db, arena));
}

// suite.ts:123 escapes LIKE wildcards in the searched text
test "要找的文字里的 LIKE 通配符按字面匹配" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const rows = try chain.from(Post).where(.{p.title.contains("_")}).select(struct { t: []const u8 }, .{ .t = p.title }).toList(db, arena);
    try expectEqual(1, rows.len);
    try expectEqualStrings("orm_v2", rows[0].t);
    try expectEqual(1, try chain.from(Post).where(.{p.title.endsWith("100%")}).count(db, arena));
}

// suite.ts:140 filters through navigations and implicit subqueries
test "经过导航和隐式子查询过滤" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const up = u.posts().it;
    const names = try chain.from(User).where(.{ u.company().name.eq("acme"), u.posts().any(.{up.title.startsWith("orm")}) }).orderBy(.{u.id}).select(Name, .{}).toList(db, arena);
    try expectNames(&.{ "alice", "bob" }, names);
    try expectEqual(1, try chain.from(User).where(.{u.posts().none(.{})}).count(db, arena));
}

// suite.ts:158 selects nullable navigations, aggregates and nested objects
test "可空的导航列、导航上的聚合、归成一组的对象" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const up = u.posts().it;
    const Row = struct { name: []const u8, company: ?[]const u8, stats: struct { posts: i64, big: i64, max: ?[]const u8 } };
    const rows = try chain.from(User).orderBy(.{u.id}).select(Row, .{
        .company = u.company().name,
        .stats = .{ .posts = u.posts().count(), .big = u.posts().where(.{up.amount.gt("100")}).count(), .max = u.posts().max(up.title) },
    }).toList(db, arena);
    try expectEqual(3, rows.len);
    const expected = [_]struct { []const u8, ?[]const u8, i64, i64, ?[]const u8 }{
        .{ "alice", "acme", 2, 1, "sql 100%" },
        .{ "bob", "acme", 2, 0, "orm_v2" },
        .{ "carol", null, 0, 0, null },
    };
    for (expected, rows) |e, r| {
        try expectEqualStrings(e[0], r.name);
        try expectOptString(e[1], r.company);
        try expectEqual(e[2], r.stats.posts);
        try expectEqual(e[3], r.stats.big);
        try expectOptString(e[4], r.stats.max);
    }
}

fn expectOptString(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |e| try expectEqualStrings(e, actual orelse return error.TestExpectedEqual) else try expectEqual(null, actual);
}

// suite.ts:180 assembles object trees with toList, nested two levels
test "toList 拼两层对象树，每层一条语句" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var rec: fixture.Recorder = .{ .db = env.db };
    const up = u.posts().it;
    const upc = up.comments().it;
    const Body = struct { body: []const u8 };
    const PostCard = struct { title: []const u8, author: []const u8, comments: []const Body };
    const Row = struct { name: []const u8, posts: []const PostCard };
    const rows = try chain.from(User).where(.{u.company().name.eq("acme")}).orderBy(.{u.id}).select(Row, .{
        .posts = u.posts().where(.{up.amount.gt("2")}).orderBy(.{up.id.desc()}).toList(.{
            .author = up.user().name,
            .comments = up.comments().orderBy(.{upc.id}).toList(.{}),
        }),
    }).toList(&rec, arena);
    try expectEqual(2, rows.len);
    try expectEqualStrings("alice", rows[0].name);
    try expectEqual(2, rows[0].posts.len);
    try expectEqualStrings("sql 100%", rows[0].posts[0].title);
    try expectEqualStrings("alice", rows[0].posts[0].author);
    try expectEqual(0, rows[0].posts[0].comments.len);
    try expectEqualStrings("orm tips", rows[0].posts[1].title);
    try expectEqual(2, rows[0].posts[1].comments.len);
    try expectEqualStrings("nice", rows[0].posts[1].comments[0].body);
    try expectEqualStrings("thanks", rows[0].posts[1].comments[1].body);
    try expectEqualStrings("bob", rows[1].name);
    try expectEqual(1, rows[1].posts.len);
    try expectEqualStrings("hello", rows[1].posts[0].title);
    try expectEqualStrings("bob", rows[1].posts[0].author);
    try expectEqual(3, rec.statements.items.len);
}

// suite.ts:263 pages with a total count
test "分页带总数" {
    var env = try fixture.seeded();
    defer env.deinit();
    const page = try chain.from(Post).orderBy(.{p.id}).select(struct { id: i64 }, .{}).toPage(env.db, env.arena(), 2, 3);
    try expectEqual(1, page.rows.len);
    try expectEqual(4, page.rows[0].id);
    try expectEqual(4, page.total);
    try expectEqual(2, page.page);
    try expectEqual(3, page.size);
}

// suite.ts:273 reuses builders without leaking state
test "构建器可以重用，接着写不会改到原来的" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const base = chain.from(Post).where(.{p.title.startsWith("orm")});
    try expectEqual(2, try base.count(db, arena));
    try expectEqual(1, (try base.where(.{p.user().name.eq("bob")}).toList(db, arena)).len);
    try expectEqual(2, (try base.toList(db, arena)).len);
    try expectEqual(true, try base.exists(db, arena));
}

// suite.ts:335 combines and / or / not helpers
test "and / or / not 组合" {
    var env = try fixture.seeded();
    defer env.deinit();
    const n = try chain.from(User).where(.{chain.or_(.{ .{ u.age.ge(18), u.name.eq("alice") }, u.company().id.isNull() })}).count(env.db, env.arena());
    try expectEqual(2, n);
}

// suite.ts:370 runs subqueries through deep navigation
test "子查询里继续导航，多对一连着走几层" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const c = refs.company;
    const cu = c.users().it;
    const cup = cu.posts().it;
    const companies = try chain.from(Company).where(.{c.users().any(.{cu.posts().any(.{cup.comments().any(.{})})})}).select(Name, .{}).toList(db, arena);
    try expectNames(&.{"acme"}, companies);
    try expectEqual(2, try chain.from(Comment).where(.{refs.comment.post().user().company().name.eq("acme")}).count(db, arena));
}
