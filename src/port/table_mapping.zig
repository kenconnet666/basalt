//! 移植自 easy-query-ts（提交 817d60b）：换表名（suite.ts 的 mapTables、`test/test/map-tables-ddl.test.ts`）、
//! 换 schema（`sqlite.tenant.test.ts` 的 inSchema）。
//! 和原版的不同：换表名是执行器的包装 `orm.mapTables(&db, .{ .{ Post, "t_post_old" } })` / `orm.inSchema(&db, "archive", .{ A, B })`，
//! 发出去的语句里整词替换表名（导航、子查询、建删表都跟着换）；inSchema 要列出实体。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// suite.ts:2563 replaces tables for a whole query tree with mapTables
test "mapTables：整棵查询树的表都换（导航、对多的子查询也是）" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    try env.exec("CREATE TABLE t_post_old AS SELECT * FROM t_post WHERE id <= 2");
    defer env.exec("DROP TABLE t_post_old") catch {};
    const archive = orm.mapTables(env.db, .{.{ fixture.Post, "t_post_old" }});
    try expectEqual(2, try chain.from(fixture.Post).count(archive, arena));
    try expectEqual(4, try chain.from(fixture.Post).count(env.db, arena));
    const p = refs.post;
    const owners = try chain.from(fixture.Post).orderBy(.{p.id}).select(struct { title: []const u8, owner: []const u8 }, .{ .owner = p.user().name }).toList(archive, arena);
    try expectEqual(2, owners.len);
    try expectEqualStrings("alice", owners[1].owner);
    const u = refs.user;
    const counts = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, posts: i64 }, .{ .posts = u.posts().count() }).toList(archive, arena);
    try expectEqual(2, counts[0].posts);
    try expectEqual(0, counts[1].posts);
    try expectEqual(0, (try chain.from(fixture.User).where(.{u.posts().any(.{refs.user.posts().it.id.eq(3)})}).toList(archive, arena)).len);
}

// map-tables-ddl.test.ts:8 createTables、dropTables 传原实体时只动映射后的表
test "换了表名的执行器上建删表：传原实体时只动换过的表" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const archive = orm.mapTables(env.db, .{.{ fixture.Post, "t_post_archive" }});
    const before = try chain.from(fixture.Post).count(env.db, arena);
    try orm.ddl.createTables(archive, arena, fixture.Post);
    try expect(try orm.ddl.tableExists(archive, arena, fixture.Post));
    try expectEqual(0, try chain.from(fixture.Post).count(archive, arena));
    try orm.ddl.dropTables(archive, arena, fixture.Post);
    try expect(!try orm.ddl.tableExists(archive, arena, fixture.Post));
    try expectEqual(before, try chain.from(fixture.Post).count(env.db, arena));
}

const Rec = struct {
    sql: []const u8 = "",
    arena: std.mem.Allocator,
    pub fn onExecute(self: *Rec, ev: orm.ExecEvent) void {
        self.sql = self.arena.dupe(u8, ev.sql) catch ev.sql;
    }
};

// map-tables-ddl.test.ts:22 createTablesSql 渲染映射后的表名
test "换了表名的执行器发出去的建表语句是换过的表名" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    var rec: Rec = .{ .arena = arena };
    const archive = orm.mapTables(orm.observe(env.db, std.testing.io, &rec), .{.{ fixture.Post, "t_post_archive" }});
    try orm.ddl.dropTables(archive, arena, fixture.Post);
    try expectEqualStrings("DROP TABLE IF EXISTS t_post_archive CASCADE", rec.sql);
}

// sqlite.tenant.test.ts:87 inSchema puts every table (or the listed ones) under another schema
test "inSchema：把列出的实体的表放到另一个 schema 下，再包一层可以把其中几张放到别处" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    var rec: Rec = .{ .arena = arena };
    const obs = orm.observe(env.db, std.testing.io, &rec);
    const archived = orm.inSchema(obs, "archive", .{ fixture.Post, fixture.User });
    const p = refs.post;
    const q = chain.from(fixture.Post).select(struct { owner: []const u8 }, .{ .owner = p.user().name });
    // schema 不存在，语句会失败；只看发出去的 SQL
    _ = q.toList(archived, arena) catch {};
    try expect(std.mem.find(u8, rec.sql, "FROM archive.t_post t0 INNER JOIN archive.t_user t1") != null or std.mem.find(u8, rec.sql, "FROM archive.t_post t0 LEFT JOIN archive.t_user t1") != null);
    const some = orm.inSchema(archived, "hot", .{fixture.User});
    _ = q.toList(some, arena) catch {};
    try expect(std.mem.find(u8, rec.sql, "FROM archive.t_post t0") != null and std.mem.find(u8, rec.sql, "JOIN hot.t_user t1") != null);
}
