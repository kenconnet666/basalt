//! 移植自 easy-query-ts `packages/test/test/changes.test.ts`（提交 817d60b）：差异更新、表达式更新的 withVersion、自定义版本规则。
//! 和原版的不同：自定义版本是实体上的 `pub const optimistic_lock = .{ .field = .rev, .initial = …, .next = … }`（两个函数），
//! 写错的声明是编译错误；没有变化时 render 是 error.NothingChanged、改主键是 error.KeyChanged。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const User = fixture.User;
const Doc = fixture.Doc;

// changes.test.ts:11 只 set 变了的列；没有变化不发语句；按列的类型比较
test "只 set 变了的列；没有变化不发语句；按列的类型比较" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const before = (try chain.from(User).find(env.db, arena, 1)).?;
    var rec: fixture.Recorder = .{ .db = env.db };
    // 内容相同的新对象：时刻比微秒、JSON 比内容，都算没变
    var same = before;
    same.attrs = .{ .tags = try arena.dupe([]const u8, before.attrs.tags) };
    try expectEqual(0, try chain.update(User).changes(before, same).execute(&rec, arena));
    try expectEqual(0, rec.statements.items.len);
    try std.testing.expectError(error.NothingChanged, chain.update(User).changes(before, same).render(.postgres, arena));
    // 只给表单提交的几项
    try expectEqual(1, try chain.update(User).changes(before, .{ .name = "alice2", .age = @as(?i32, 30) }).execute(&rec, arena));
    try expectEqual(1, rec.statements.items.len);
    try expectEqualStrings("UPDATE t_user AS t0 SET name = $1 WHERE t0.id = $2", rec.statements.items[0]);
    try std.testing.expectError(error.KeyChanged, chain.update(User).changes(before, .{ .id = @as(i64, 2) }).execute(&rec, arena));
}

// changes.test.ts:37 带版本列时按 before 的版本定位，写入下一个版本；旧的 before 再保存就报错
test "带版本列时按 before 的版本定位；旧的 before 再保存是 VersionConflict" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(.{ .title = "a", .created_by = "u", .secret = fixture.Secret{ .text = "s" } }).execute(db, arena);
    const before = (try chain.from(Doc).find(db, arena, 1)).?;
    _ = try chain.update(Doc).changes(before, .{ .title = "b" }).execute(db, arena);
    const after = (try chain.from(Doc).find(db, arena, 1)).?;
    try expectEqualStrings("b", after.title);
    try expectEqual(1, after.version);
    try std.testing.expectError(error.VersionConflict, chain.update(Doc).changes(before, .{ .title = "c" }).execute(db, arena));
}

// changes.test.ts:51 表达式更新 withVersion：条件带版本、写入下一个；版本对不上就报错
test "表达式更新 withVersion：条件带版本、写入下一个；对不上是 VersionConflict" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const d = refs.doc;
    _ = try chain.insert(Doc).values(.{ .title = "a", .created_by = "u", .secret = fixture.Secret{ .text = "s" } }).execute(db, arena);
    const st = try chain.update(Doc).set(.{ .title = "b" }).where(.{d.id.eq(1)}).withVersion(0).render(.postgres, arena);
    try expect(std.mem.find(u8, st.sql, "version = version + 1") != null);
    try expect(std.mem.find(u8, st.sql, " AND t0.version = $") != null);
    _ = try chain.update(Doc).set(.{ .title = "b" }).where(.{d.id.eq(1)}).withVersion(0).execute(db, arena);
    try std.testing.expectError(error.VersionConflict, chain.update(Doc).set(.{ .title = "c" }).where(.{d.id.eq(1)}).withVersion(0).execute(db, arena));
    try expectEqual(1, (try chain.from(Doc).find(db, arena, 1)).?.version);
}

// changes.test.ts:79 自定义版本规则：UUID 版本
test "自定义版本规则：文字版本" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const V = fixture.VNote;
    V.rev_counter = 0;
    _ = try chain.insert(V).values(.{ .body = "a" }).execute(db, arena);
    const before = (try chain.from(V).find(db, arena, 1)).?;
    try expectEqualStrings("r0", before.rev);
    _ = try chain.update(V).changes(before, .{ .body = "b" }).execute(db, arena);
    try expectEqualStrings("r1", (try chain.from(V).find(db, arena, 1)).?.rev);
    // 表达式更新没给 withVersion：照样换成下一个版本
    _ = try chain.update(V).set(.{ .body = "c" }).where(.{refs.v_note.id.eq(1)}).execute(db, arena);
    try expectEqualStrings("r2", (try chain.from(V).find(db, arena, 1)).?.rev);
}
