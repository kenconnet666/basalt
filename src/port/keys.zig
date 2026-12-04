//! 移植自 easy-query-ts `packages/test/test/keys.test.ts`（提交 817d60b）：按主键查。
//! 和原版的不同：复合主键传错是编译错误（compile_errors.zig），不是运行期报错；findOrThrow 写成 `find(…) orelse error.NotFound`，
//! 报错是 error.NotFound（没有自定义的消息）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn withMembers() !fixture.Env {
    var env = try fixture.seeded();
    errdefer env.deinit();
    const members = [_]fixture.Member{ .{ .tenant_id = 1, .id = 7, .name = "ann" }, .{ .tenant_id = 2, .id = 7, .name = "ben" } };
    _ = try chain.insert(fixture.Member).values(@as([]const fixture.Member, &members)).execute(env.db, env.arena());
    return env;
}

// keys.test.ts:24 find：单列主键传值，复合主键传 { 列: 值 }；没有时 undefined
test "find：单列主键传值，复合主键传带这几个字段的结构体；没有时是 null" {
    var env = try withMembers();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    try expectEqualStrings("alice", (try chain.from(fixture.User).find(db, arena, 1)).?.name);
    try expectEqual(null, try chain.from(fixture.User).find(db, arena, -1));
    try expectEqualStrings("ben", (try chain.from(fixture.Member).find(db, arena, .{ .tenant_id = 2, .id = 7 })).?.name);
}

// keys.test.ts:38 whereKey / whereKeys：渲染成主键条件；一组主键是 IN，复合主键是 OR，空数组一行都不匹配
test "whereKey / whereKeys：主键条件，一组主键是数组参数，复合主键按行对齐，空切片一行都不匹配" {
    var env = try withMembers();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const cols = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.attrs, t0.created_at FROM t_user t0";
    try fixture.expectSql(chain.from(fixture.User).whereKey(1), .{}, cols ++ " WHERE t0.id = $1", &.{.{ .int = 1 }});
    const two: []const i64 = &.{ 1, 2 };
    try fixture.expectSql(chain.from(fixture.User).whereKeys(two), .{}, cols ++ " WHERE t0.id = ANY($1)", &.{.{ .list = &.{ .{ .int = 1 }, .{ .int = 2 } } }});
    const keys = [_]struct { tenant_id: i32, id: i32 }{ .{ .tenant_id = 1, .id = 7 }, .{ .tenant_id = 2, .id = 7 } };
    const members = try chain.from(fixture.Member).whereKeys(@as([]const @TypeOf(keys[0]), &keys)).orderBy(.{refs.member.tenant_id}).toList(db, arena);
    try expectEqual(2, members.len);
    try expectEqualStrings("ann", members[0].name);
    try expectEqualStrings("ben", members[1].name);
    const empty: []const i64 = &.{};
    try expectEqual(0, (try chain.from(fixture.User).whereKeys(empty).toList(db, arena)).len);
}

// keys.test.ts:61 firstOrThrow / findOrThrow：查不到时抛 NotFoundError，带上说明
test "firstOrThrow：查不到是 error.NotFound" {
    var env = try withMembers();
    defer env.deinit();
    const u = refs.user;
    try expectEqualStrings("alice", (try chain.from(fixture.User).where(.{u.id.eq(1)}).firstOrThrow(env.db, env.arena())).name);
    try std.testing.expectError(error.NotFound, chain.from(fixture.User).where(.{u.id.eq(-1)}).firstOrThrow(env.db, env.arena()));
    const missing = chain.from(fixture.User).find(env.db, env.arena(), -1) catch unreachable;
    try expectEqual(null, missing);
}

// keys.test.ts:30 find 之前可以 select、where，按主键再筛一次
test "find 之前可以 select、where" {
    var env = try withMembers();
    defer env.deinit();
    const u = refs.user;
    const card = (try chain.from(fixture.User).select(struct { id: i64, company: ?[]const u8 }, .{ .company = u.company().name }).find(env.db, env.arena(), 1)).?;
    try expectEqual(1, card.id);
    try expectEqualStrings("acme", card.company.?);
}
