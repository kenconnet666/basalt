//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 column rules 组（提交 817d60b）。
//! 枚举校验、加密列在 P5。只插入的列是实体上的 `pub const insert_only = .{.created_by};`，set 里写它是编译错误。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Doc = fixture.Doc;
const d = refs.doc;

const NewDoc = struct { title: []const u8, created_by: []const u8, secret: fixture.Secret };

fn doc(title: []const u8) NewDoc {
    return .{ .title = title, .created_by = "ann", .secret = .{ .text = "hello" } };
}

// suite.ts:3016 ignores the version when asked and guards deletes by version (official VersionTest)
test "ignoreVersion；带版本的删除" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(@as([]const NewDoc, &.{ doc("a"), doc("b") })).execute(db, arena);
    const rows = try chain.from(Doc).orderBy(.{d.id}).toList(db, arena);
    const a = rows[0];
    const b = rows[1];
    // ignoreVersion：表达式更新不换版本，entity(row) 不要求、也不带版本条件
    _ = try chain.update(Doc).set(.{ .title = "a1" }).where(.{d.id.eq(a.id)}).ignoreVersion().execute(db, arena);
    var stale = a;
    stale.title = "a2";
    stale.version = 41;
    _ = try chain.update(Doc).ignoreVersion().entity(stale).execute(db, arena);
    const after = (try chain.from(Doc).find(db, arena, a.id)).?;
    try expectEqualStrings("a2", after.title);
    try expectEqual(0, after.version);
    // 带版本的删除：版本不对报错，对了才删（逻辑删除顺带换版本）
    var wrong = b;
    wrong.version = 7;
    try std.testing.expectError(error.VersionConflict, chain.delete(Doc).entity(wrong).execute(db, arena));
    try expectEqual(1, try chain.delete(Doc).entity(b).execute(db, arena));
    const removed = (try chain.from(Doc).without(.soft_delete).find(db, arena, b.id)).?;
    try std.testing.expect(removed.deleted);
    try expectEqual(1, removed.version);
}

// suite.ts:3055 never updates insert-only columns
test "只插入的列不更新" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(doc("a")).execute(db, arena);
    // set 里写它是编译错误（compile_errors.zig）；整行更新不写它
    var row = try chain.from(Doc).single(db, arena);
    row.title = "a2";
    row.created_by = "bob";
    _ = try chain.update(Doc).entity(row).execute(db, arena);
    try expectEqualStrings("ann", (try chain.from(Doc).single(db, arena)).created_by);
}

// suite.ts:2828 turns delete into an update and hides soft-deleted rows
test "delete 改写成把删除标记设上，删掉的行查不到、改不到；hardDelete 才是物理删除" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const docs = [_]NewDoc{ doc("a"), doc("b"), doc("c") };
    _ = try chain.insert(Doc).values(@as([]const NewDoc, &docs)).execute(db, arena);
    try expectEqual(1, try chain.delete(Doc).where(.{d.id.eq(1)}).execute(db, arena));
    try expectEqual(2, try chain.from(Doc).count(db, arena));
    // 单条语句关掉过滤，能看到被逻辑删除的行
    const all = try chain.from(Doc).without(.soft_delete).orderBy(.{d.id}).toList(db, arena);
    for ([_]struct { []const u8, bool }{ .{ "a", true }, .{ "b", false }, .{ "c", false } }, all) |e, r| {
        try expectEqualStrings(e[0], r.title);
        try expectEqual(e[1], r.deleted);
    }
    // 已经删除的行读不到，再删一次什么也没做；更新也碰不到它
    try expectEqual(0, try chain.delete(Doc).where(.{d.id.eq(1)}).execute(db, arena));
    try expectEqual(0, try chain.update(Doc).set(.{ .title = "x" }).where(.{d.id.eq(1)}).execute(db, arena));
    try expectEqual(1, try chain.delete(Doc).where(.{d.id.eq(1)}).hardDelete().execute(db, arena));
    try expectEqual(2, try chain.from(Doc).without(.soft_delete).count(db, arena));
}

// suite.ts:2884 fills client defaults on insert and update-time values on update
test "插入时按规则填值、更新时按规则写，显式给了的用给的" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    // 原版一次插两行、第二行多给 token；Zig 里一批的行是同一个类型，分两次插
    _ = try chain.insert(Doc).values(doc("a")).execute(db, arena);
    _ = try chain.insert(Doc).values(.{ .title = "b", .created_by = "ann", .secret = fixture.Secret{ .text = "hello" }, .token = "mine" }).execute(db, arena);
    const rows = try chain.from(Doc).orderBy(.{d.id}).toList(db, arena);
    try expectEqual(2, rows.len);
    for ([_][]const u8{ "tok", "mine" }, rows) |token, r| {
        try expectEqualStrings(token, r.token);
        try expectEqual(fixture.DocStatus.draft, r.status);
        try expectEqual(false, r.deleted);
        try expectEqual(0, r.version);
        try expectEqual(null, r.updated_at);
    }
    _ = try chain.update(Doc).set(.{ .title = "a2" }).where(.{d.id.eq(1)}).execute(db, arena);
    const a = (try chain.from(Doc).find(db, arena, 1)).?;
    try expectEqualStrings("2026-05-06T07:08:09.000Z", try arena.print("{f}", .{a.updated_at.?}));
    const given = try orm.DateTime.parse("2030-01-01T00:00:00.000Z");
    _ = try chain.update(Doc).set(.{ .title = "b2", .updated_at = given }).where(.{d.id.eq(2)}).execute(db, arena);
    try expectEqual(given, (try chain.from(Doc).find(db, arena, 2)).?.updated_at.?);
}

// suite.ts:2954 guards updates by version and bumps it on every update
test "按版本守住整行更新，每次更新版本加一" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(doc("a")).execute(db, arena);
    const stale = (try chain.from(Doc).first(db, arena)).?;
    try expectEqual(0, stale.version);
    var first = stale;
    first.title = "first";
    _ = try chain.update(Doc).entity(first).execute(db, arena);
    try expectEqual(1, (try chain.from(Doc).first(db, arena)).?.version);
    // 还拿着版本 0 的旧数据去更新：条件不满足，一行也没改到
    var second = stale;
    second.title = "second";
    try std.testing.expectError(error.VersionConflict, chain.update(Doc).entity(second).execute(db, arena));
    try expectEqualStrings("first", (try chain.from(Doc).first(db, arena)).?.title);
    // 表达式更新没有版本条件，但同样让版本加 1，别人手里的旧版本随之失效
    _ = try chain.update(Doc).set(.{ .title = "third" }).where(.{d.id.eq(1)}).execute(db, arena);
    try expectEqual(2, (try chain.from(Doc).first(db, arena)).?.version);
}
