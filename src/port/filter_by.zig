//! 移植自 easy-query-ts `packages/test/test/filter-by.test.ts`（提交 817d60b）：动态排序和 table() 的白名单。
//! filterBy（按输入对象筛选）在 P8。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const p = refs.post;
const Title = struct { title: []const u8 };

fn expectTitles(expected: []const []const u8, rows: []const Title) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.title);
}

// filter-by.test.ts:59 动态排序只认登记的名字
test "sortBy：只认登记的名字，排在静态的 orderBy 前面" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    const keys = .{ .amount = p.amount, .author = p.user().name };
    const base = chain.from(fixture.Post).orderBy(.{p.id}).select(Title, .{});
    try expectTitles(&.{ "sql 100%", "orm tips", "hello", "orm_v2" }, try (try base.sortBy("-amount", keys, &diag)).toList(env.db, env.arena()));
    try expectTitles(&.{ "orm_v2", "hello", "orm tips", "sql 100%" }, try (try base.sortBy("author desc", keys, &diag)).toList(env.db, env.arena()));
    try std.testing.expectError(error.InvalidRequest, chain.from(fixture.Post).sortBy("title", .{ .amount = p.amount }, &diag));
    try std.testing.expectFmt("cannot sort by 'title' (allowed: amount)", "{f}", .{diag});
}

// filter-by.test.ts:76 table() 的 filterable / sortable 白名单
test "table：自己列的 filterable / sortable 白名单" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    const q = chain.from(fixture.Post).select(struct { id: i64, title: []const u8, amount: fixture.Amount }, .{});
    const page = try q.table(env.db, env.arena(), .{ .searches = &.{.{ .key = "title", .text = "orm" }}, .sort = "-amount" }, .{ .filterable = .{ .title = p.title }, .sortable = .{ .amount = p.amount } }, &diag);
    try expectEqual(2, page.rows.len);
    try expectEqualStrings("orm tips", page.rows[0].title);
    try expectEqualStrings("orm_v2", page.rows[1].title);
    try std.testing.expectError(error.InvalidRequest, q.table(env.db, env.arena(), .{ .filters = &.{.{ .key = "amount", .values = &.{"1.25"} }} }, .{ .filterable = .{ .title = p.title } }, &diag));
    try std.testing.expectError(error.InvalidRequest, q.table(env.db, env.arena(), .{ .sort = "id" }, .{ .sortable = .{ .amount = p.amount } }, &diag));
}
