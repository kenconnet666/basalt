//! 移植自 easy-query-ts `packages/test/test/fill.test.ts`（提交 817d60b）：按键填充（Java 版的 fillMany / fillOne）。
//! 和原版的不同：查询不绑定库（执行时才给执行器），「查询来自另一个库」不适用；带 limit 的查询是编译错误
//! （src/compile_errors.zig）；字段声明成 `[]const 那个查询的行`（fillOne 是 `?行`）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const u = refs.user;
const p = refs.post;
const c = refs.company;

const PostRow = struct { title: []const u8, comments: []const struct { body: []const u8 } };
const CompanyRow = struct { name: []const u8 };

// fill.test.ts:35 按键拼成数组或一行，嵌套的 toList 照常；一批键只查一次
test "按键拼成数组或一行，嵌套的 toList 照常；一批键只查一次" {
    var env = try fixture.seeded();
    defer env.deinit();
    var rec: fixture.Recorder = .{ .db = env.db };
    const posts = chain.from(fixture.Post).orderBy(.{p.id}).select(PostRow, .{ .comments = p.comments().toList(.{}) });
    const companies = chain.from(fixture.Company).select(CompanyRow, .{});
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, posts: []const PostRow, company: ?CompanyRow }, .{
        .posts = posts.fillMany(p.user_id, u.id),
        .company = companies.fillOne(c.id, u.company_id),
    }).toList(&rec, env.arena());
    try expectEqual(3, rows.len);
    try expectEqualStrings("alice", rows[0].name);
    try expectEqual(2, rows[0].posts.len);
    try expectEqualStrings("orm tips", rows[0].posts[0].title);
    try expectEqual(2, rows[0].posts[0].comments.len);
    try expectEqualStrings("nice", rows[0].posts[0].comments[0].body);
    try expectEqualStrings("thanks", rows[0].posts[0].comments[1].body);
    try expectEqualStrings("sql 100%", rows[0].posts[1].title);
    try expectEqual(0, rows[0].posts[1].comments.len);
    try expectEqualStrings("acme", rows[0].company.?.name);
    try expectEqualStrings("orm_v2", rows[1].posts[0].title);
    try expectEqualStrings("hello", rows[1].posts[1].title);
    try expectEqualStrings("acme", rows[1].company.?.name);
    try expectEqual(0, rows[2].posts.len);
    try expectEqual(null, rows[2].company);
    // 主查询、帖子、帖子的评论、公司：各一条；公司只查一个键（carol 的公司是 NULL，不去查）
    try expectEqual(4, rec.statements.items.len);
    try expect(std.mem.find(u8, rec.statements.items[3], "t0.id = ANY($1)") != null);
    try expectEqual(1, rec.params.items[3][0].list.len);
}
