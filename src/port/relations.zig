//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 many-to-many and composite relations 组（提交 817d60b）。
//! 和原版的不同：关系写在实体的 relations 里（`orm.manyOn` / `orm.oneOn` / `orm.pathMany` / `orm.pathOne`，复合外键写元组）；
//! select 里的条件（原版的 `has: u.bigPosts.any()`）改成 where 里断言。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const u = refs.user;
const Name = struct { name: []const u8 };

fn expectNames(expected: []const []const u8, rows: anytype) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.name);
}

const Title = struct { title: []const u8 };

// suite.ts:1240 relations on any condition: manyOn / oneOn (official navigate/dotcolumn, many2many2)
test "任意条件的关系：manyOn / oneOn" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, big: i64, titles: []const Title, grouped: i64 }, .{
        .big = u.big_posts().count(),
        .titles = u.big_posts().toList(.{}),
        .grouped = u.big_posts().groupJoin().count(),
    }).toList(db, arena);
    try expectNames(&.{ "alice", "bob", "carol" }, rows);
    for ([_]i64{ 1, 0, 0 }, rows) |n, r| {
        try expectEqual(n, r.big);
        try expectEqual(n, r.grouped);
        try expectEqual(n, @as(i64, @intCast(r.titles.len)));
    }
    try expectEqualStrings("sql 100%", rows[0].titles[0].title);
    try expectNames(&.{"alice"}, try chain.from(fixture.User).where(.{u.big_posts().any(.{})}).select(Name, .{}).toList(db, arena));
    const p = refs.post;
    const authors = try chain.from(fixture.Post).orderBy(.{p.id}).select(struct { name: ?[]const u8 }, .{ .name = p.author().name }).toList(db, arena);
    for ([_][]const u8{ "alice", "alice", "bob", "bob" }, authors) |e, a| try expectEqualStrings(e, a.name.?);
}

// suite.ts:1266 path relations: a de-duplicated bridge over several navigations
test "直达关系：经几段导航的桥，经几条路到同一行只算一次" {
    var env = try fixture.withRoles();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const pr = u.peers().it;
    const users = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, peers: i64, names: []const Name }, .{
        .peers = u.peers().count(),
        .names = u.peers().orderBy(.{pr.id}).toList(.{}),
    }).toList(db, arena);
    try expectNames(&.{ "alice", "bob", "carol" }, users);
    for ([_]i64{ 2, 2, 0 }, users) |n, r| try expectEqual(n, r.peers);
    try expectNames(&.{ "alice", "bob" }, users[0].names);
    try expectNames(&.{ "alice", "bob" }, users[1].names);
    try expectEqual(0, users[2].names.len);
    const c = refs.company;
    const cp = c.posts().it;
    const companies = try chain.from(fixture.Company).orderBy(.{c.id}).select(struct { name: []const u8, posts: i64, big: i64 }, .{
        .posts = c.posts().count(),
        .big = c.posts().where(.{cp.amount.gt("1000")}).count(),
    }).toList(db, arena);
    try expectNames(&.{ "acme", "globex" }, companies);
    try expectEqual(4, companies[0].posts);
    try expectEqual(1, companies[0].big);
    try expectEqual(0, companies[1].posts);
    const p = refs.post;
    const post = (try chain.from(fixture.Post).select(struct { title: []const u8, company: ?[]const u8 }, .{ .company = p.company().name }).find(db, arena, 1)).?;
    try expectEqualStrings("orm tips", post.title);
    try expectEqualStrings("acme", post.company.?);
}

// suite.ts:1364 matches composite foreign keys on every column
test "复合外键每一列都比" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    // m1 与 m3 的 id 相同、租户不同：只比较 id 会把租户 2 的笔记算到 m1 头上
    const members = [_]fixture.Member{ .{ .tenant_id = 1, .id = 1, .name = "m1" }, .{ .tenant_id = 1, .id = 2, .name = "m2" }, .{ .tenant_id = 2, .id = 1, .name = "m3" } };
    _ = try chain.insert(fixture.Member).values(@as([]const fixture.Member, &members)).execute(db, arena);
    const N = struct { tenant_id: i32, member_id: i32, body: []const u8 };
    const notes = [_]N{ .{ .tenant_id = 1, .member_id = 1, .body = "a" }, .{ .tenant_id = 1, .member_id = 1, .body = "b" }, .{ .tenant_id = 2, .member_id = 1, .body = "c" }, .{ .tenant_id = 1, .member_id = 2, .body = "d" } };
    _ = try chain.insert(fixture.Note).values(@as([]const N, &notes)).execute(db, arena);
    const m = refs.member;
    const mn = m.notes().it;
    const rows = try chain.from(fixture.Member).orderBy(.{ m.tenant_id, m.id }).select(struct { name: []const u8, count: i64, notes: []const struct { body: []const u8 } }, .{
        .count = m.notes().count(),
        .notes = m.notes().orderBy(.{mn.body}).toList(.{}),
    }).toList(db, arena);
    try expectNames(&.{ "m1", "m2", "m3" }, rows);
    const want = [_][]const []const u8{ &.{ "a", "b" }, &.{"d"}, &.{"c"} };
    for (want, rows) |w, r| {
        try expectEqual(w.len, @as(usize, @intCast(r.count)));
        try expectEqual(w.len, r.notes.len);
        for (w, r.notes) |b, n| try expectEqualStrings(b, n.body);
    }
}

// suite.ts:1302 filters and counts through the junction table
test "多对多：经中间表过滤和计数" {
    var env = try fixture.withRoles();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const ur = u.roles().it;
    const q = chain.from(fixture.User).orderBy(.{u.id}).select(Name, .{});
    try expectNames(&.{ "alice", "bob" }, try q.where(.{u.roles().any(.{ur.name.eq("dev")})}).toList(db, arena));
    try expectNames(&.{"alice"}, try q.where(.{u.roles().any(.{ur.name.eq("admin")})}).toList(db, arena));
    try expectNames(&.{ "bob", "carol" }, try q.where(.{u.roles().none(.{ur.name.eq("admin")})}).toList(db, arena));
    const counts = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, roles: i64 }, .{ .roles = u.roles().count() }).toList(db, arena);
    try expectNames(&.{ "alice", "bob", "carol" }, counts);
    for ([_]i64{ 2, 1, 0 }, counts) |n, c| try expectEqual(n, c.roles);
}

// suite.ts:1329 builds object trees through the junction table, with per-parent limits
test "多对多：经中间表拼对象树，每个父项的第一条" {
    var env = try fixture.withRoles();
    defer env.deinit();
    const ur = u.roles().it;
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, roles: []const Name, first: ?Name }, .{
        .roles = u.roles().orderBy(.{ur.name}).toList(.{}),
        .first = u.roles().orderBy(.{ur.name.desc()}).first(.{}),
    }).toList(env.db, env.arena());
    try expectNames(&.{ "alice", "bob", "carol" }, rows);
    try expectNames(&.{ "admin", "dev" }, rows[0].roles);
    try expectEqualStrings("dev", rows[0].first.?.name);
    try expectNames(&.{"dev"}, rows[1].roles);
    try expectEqualStrings("dev", rows[1].first.?.name);
    try expectEqual(0, rows[2].roles.len);
    try expectEqual(null, rows[2].first);
}

// suite.ts:1347 works from the other side too
test "多对多：从另一边走也一样" {
    var env = try fixture.withRoles();
    defer env.deinit();
    const r = refs.role;
    const ru = r.users().it;
    const rows = try chain.from(fixture.Role).orderBy(.{r.id}).select(struct { name: []const u8, users: []const Name }, .{
        .users = r.users().orderBy(.{ru.id}).toList(.{}),
    }).toList(env.db, env.arena());
    try expectNames(&.{ "admin", "dev", "ops" }, rows);
    try expectNames(&.{"alice"}, rows[0].users);
    try expectNames(&.{ "alice", "bob" }, rows[1].users);
    try expectEqual(0, rows[2].users.len);
}
