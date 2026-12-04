//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 many-to-many and composite relations 组（提交 817d60b）。
//! 任意条件的关系、直达关系、复合外键在 P3。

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
