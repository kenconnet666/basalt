//! 移植自 easy-query-ts `packages/test/test/scope.test.ts`（提交 817d60b）：可复用的通用条件。
//! 和原版的不同：不用 defineScope，就是普通的函数——收任意有这几列的引用，返回条件；实体缺列、参数不对是编译错误
//! （Zig 自己的报错，见 compile_errors.zig）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Name = struct { name: []const u8 };

/// 有 name 列的实体：名字以某个前缀开头
fn namedLike(t: anytype, prefix: []const u8) @TypeOf(t.name.startsWith(prefix)) {
    return t.name.startsWith(prefix);
}

/// 有可空 age 列的实体：成年
fn adult(t: anytype) @TypeOf(t.age.ge(18)) {
    return t.age.ge(18);
}

/// 有 tenant_id 列的实体：属于某个租户
fn ofTenant(t: anytype, id: i32) @TypeOf(t.tenant_id.eq(id)) {
    return t.tenant_id.eq(id);
}

// scope.test.ts:22 同一个条件用在不同的实体上；可以连着 apply
test "同一个条件函数用在不同的实体上，可以和别的条件写在一起" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const users = try chain.from(fixture.User).where(.{ namedLike(refs.user, "a"), adult(refs.user) }).select(Name, .{}).toList(db, arena);
    try expectEqual(1, users.len);
    try expectEqualStrings("alice", users[0].name);
    const companies = try chain.from(fixture.Company).where(.{namedLike(refs.company, "ac")}).select(Name, .{}).toList(db, arena);
    try expectEqual(1, companies.len);
    try expectEqualStrings("acme", companies[0].name);
    try expectEqual(0, try chain.from(fixture.Note).where(.{ofTenant(refs.note, 999)}).count(db, arena));
}
