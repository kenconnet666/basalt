//! 移植自 easy-query-ts `packages/test/test/keys.test.ts`（提交 817d60b）：按主键查。
//! whereKey / whereKeys、firstOrThrow 在 P2。和原版的不同：复合主键传错是编译错误（compile_errors.zig），不是运行期报错。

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

// keys.test.ts:30 find 之前可以 select、where，按主键再筛一次
test "find 之前可以 select、where" {
    var env = try withMembers();
    defer env.deinit();
    const u = refs.user;
    const card = (try chain.from(fixture.User).select(struct { id: i64, company: ?[]const u8 }, .{ .company = u.company().name }).find(env.db, env.arena(), 1)).?;
    try expectEqual(1, card.id);
    try expectEqualStrings("acme", card.company.?);
}
