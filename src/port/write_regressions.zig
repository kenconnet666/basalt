//! 移植自 easy-query-ts `packages/test/test/write-regressions.test.ts`（提交 817d60b）：查出来改完再存时更新时填的列要填新值。
//! batch、聚合保存在 P4。和原版的不同：用 fixture 的 Doc（同样有 updated_at 的 on_update），不另建表。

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
