//! 移植自 easy-query-ts `packages/test/test/guards.test.ts`（提交 817d60b）：软删除时一并写的列、库里生成的插入值、
//! 禁止物理删除、maxRows、加密列上按字面找。
//! 和原版的不同：$onDelete 是实体上的 `on_delete`（值取执行器的上下文），$default 的 SQL 是 `orm.raw("…")`；
//! hardDelete: 'forbid' 和 maxRows 是执行器上下文类型上的声明（`pub const hard_delete = .forbid;`、`pub const max_rows = 2;`），
//! 没写 hardDelete() 就删是编译错误（compile_errors.zig）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Ticket = fixture.Ticket;
const t = refs.ticket;

// guards.test.ts:34 $onDelete：逻辑删除时一并写入删除人
test "软删除时一并写删除人" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    _ = try chain.insert(Ticket).values(.{ .title = "a" }).execute(env.db, arena);
    _ = try chain.delete(Ticket).where(.{t.id.eq(1)}).execute(env.db.with(.{ .user = "u2" }), arena);
    const row = (try chain.from(Ticket).without(.soft_delete).find(env.db, arena, 1)).?;
    try expect(row.deleted);
    try expectEqualStrings("u2", row.deleted_by.?);
}

// guards.test.ts:47 插入值与 $default 可以是库里生成的 sql 片段
test "插入值和插入时的默认值可以是库里算的 SQL" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    _ = try chain.insert(Ticket).values(.{ .title = "a" }).execute(env.db, arena);
    _ = try chain.insert(Ticket).values(.{ .title = "b", .code = chain.sql([]const u8, "upper('given')", .{}) }).execute(env.db, arena);
    const codes = try chain.from(Ticket).orderBy(.{t.id}).select(struct { code: []const u8 }, .{}).toList(env.db, arena);
    try expect(std.mem.startsWith(u8, codes[0].code, "T-"));
    _ = try std.fmt.parseInt(u32, codes[0].code[2..], 10);
    try expectEqualStrings("GIVEN", codes[1].code);
}

// guards.test.ts:65 加密列上的 like：可分段的策略加密后匹配（不可分段的报错在 compile_errors.zig）
test "可分段的加密列上按字面找：搜索词加密后匹配密文" {
    try fixture.registerKeys();
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    _ = try chain.insert(Ticket).values(.{ .title = "a", .note = fixture.TicketNote.of("hello world") }).execute(env.db, arena);
    _ = try chain.insert(Ticket).values(.{ .title = "b", .note = fixture.TicketNote.of("other") }).execute(env.db, arena);
    const found = try chain.from(Ticket).where(.{t.note.contains("lo wo")}).select(struct { note: ?fixture.TicketNote }, .{}).toList(env.db, arena);
    try expectEqual(1, found.len);
    try expectEqualStrings("hello world", found[0].note.?.text);
}

/// 禁止物理删除、限制行数的执行器上下文
const Guarded = struct {
    pub const hard_delete = .forbid;
    pub const max_rows = 2;
};

// guards.test.ts:85 hardDelete: 'forbid'：没有逻辑删除的实体要显式 hard()
test "禁止物理删除：没有软删除的实体要显式 hardDelete()" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    const db = env.db.with(Guarded{});
    const Tag = fixture.Tag;
    const N = struct { name: []const u8 };
    _ = try chain.insert(Tag).values(@as([]const N, &.{ .{ .name = "a" }, .{ .name = "b" } })).execute(db, arena);
    // 没写 hardDelete() 是编译错误（compile_errors.zig）
    try expectEqual(1, try chain.delete(Tag).hardDelete().where(.{refs.tag.id.eq(1)}).execute(db, arena));
    // 有逻辑删除的照常
    _ = try chain.insert(Ticket).values(.{ .title = "a" }).execute(db, arena);
    try expectEqual(1, try chain.delete(Ticket).where(.{t.id.eq(1)}).execute(env.db.with(.{ .user = "u" }), arena));
}

// guards.test.ts:118 maxRows：没写 limit 的 toList 超了就报错；limit、toPage 不受限
test "max_rows：没写 limit 的 toList 超了是 error.TooManyRows；limit、toPage 不受限" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const db = env.db.with(Guarded{});
    try std.testing.expectError(error.TooManyRows, chain.from(fixture.User).toList(db, arena));
    try expectEqual(2, (try chain.from(fixture.Company).toList(db, arena)).len);
    try expectEqual(3, (try chain.from(fixture.User).limit(3).toList(db, arena)).len);
    try expectEqual(3, (try chain.from(fixture.User).toPage(db, arena, 1, 10)).rows.len);
}
