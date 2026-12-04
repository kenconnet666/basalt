//! 移植自 easy-query-ts `packages/test/test/write-regressions.test.ts`（提交 817d60b）：查出来改完再存时更新时填的列要填新值。
//! 和原版的不同：用 fixture 的 Doc（同样有 updated_at 的 on_update），不另建表；关联列不是主键的关系是 fixture 的 NamedAuthor / NamedBook。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Doc = fixture.Doc;

fn oneDoc() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    _ = try chain.insert(Doc).values(.{ .title = "a", .created_by = "ann", .secret = fixture.Secret{ .text = "s" } }).execute(env.db, env.arena());
    return env;
}

// write-regressions.test.ts:55 entities(rows).batch() 也一样
test "entities(rows).batch() 也用更新时填的新值" {
    var env = try oneDoc();
    defer env.deinit();
    const arena = env.arena();
    _ = try chain.insert(Doc).values(.{ .title = "b", .created_by = "ann", .secret = fixture.Secret{ .text = "s" } }).execute(env.db, arena);
    const rows = try chain.from(Doc).toList(env.db, arena);
    for (rows) |*r| {
        r.title = try arena.print("{s}!", .{r.title});
        r.updated_at = try orm.DateTime.parse("2000-01-01T00:00:00Z");
    }
    try expectEqual(2, try chain.update(Doc).entities(rows).batch().execute(env.db, arena));
    for (try chain.from(Doc).toList(env.db, arena)) |row| {
        try expectEqualStrings("2026-05-06T07:08:09.000Z", try arena.print("{f}", .{row.updated_at.?}));
        try expectEqual(1, row.version);
        try std.testing.expect(std.mem.endsWith(u8, row.title, "!"));
    }
}

// write-regressions.test.ts:84 父行只给主键时，子项的关联列从库里的行取
test "关系不在主键上：父行只给主键时，子项的关联列从库里的行取" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const A = fixture.NamedAuthor;
    const B = fixture.NamedBook;
    const NA = struct { name: []const u8 };
    _ = try chain.insert(A).values(@as([]const NA, &.{ .{ .name = "甲" }, .{ .name = "乙" } })).execute(db, arena);
    const NB = struct { author_name: []const u8, title: []const u8 };
    _ = try chain.insert(B).values(@as([]const NB, &.{ .{ .author_name = "甲", .title = "甲的旧书" }, .{ .author_name = "乙", .title = "乙的书" } })).execute(db, arena);
    _ = try chain.save(A, .{ .id = @as(i32, 1), .books = .{.{ .title = "甲的新书" }} }, .{ .books = .{ .removed = .keep } }).execute(db, arena);
    const b = refs.named_book;
    const titles = try chain.from(B).where(.{b.author_name.eq("甲")}).orderBy(.{b.id}).select(struct { title: []const u8 }, .{}).toList(db, arena);
    try expectEqual(2, titles.len);
    try expectEqualStrings("甲的旧书", titles[0].title);
    try expectEqualStrings("甲的新书", titles[1].title);
    try expectEqual(3, try chain.from(B).count(db, arena));
}

// write-regressions.test.ts:42 entity(row) 不把读出来的旧值写回去
test "entity(row) 整行更新时更新时填的列用规则的新值，不写回读出来的旧值" {
    var env = try oneDoc();
    defer env.deinit();
    var note = (try chain.from(Doc).find(env.db, env.arena(), 1)).?;
    note.title = "b";
    note.updated_at = try orm.DateTime.parse("2000-01-01T00:00:00Z");
    _ = try chain.update(Doc).entity(note).execute(env.db, env.arena());
    const saved = (try chain.from(Doc).find(env.db, env.arena(), 1)).?;
    try expectEqualStrings("b", saved.title);
    try expectEqualStrings("2026-05-06T07:08:09.000Z", try env.arena().print("{f}", .{saved.updated_at.?}));
}

// write-regressions.test.ts:70 set 明确给的值照用
test "set 明确给的值照用" {
    var env = try oneDoc();
    defer env.deinit();
    const given = try orm.DateTime.parse("2020-01-01T00:00:00.000Z");
    _ = try chain.update(Doc).set(.{ .updated_at = given }).where(.{refs.doc.id.eq(1)}).execute(env.db, env.arena());
    try expectEqual(given, (try chain.from(Doc).find(env.db, env.arena(), 1)).?.updated_at.?);
}
