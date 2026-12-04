//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 views 组（提交 817d60b）。
//! 和原版的不同：视图是「声明的结果类型 + 返回映射的函数」（结果类型要是声明的才能补全）；Zig 没有 `...` 展开，
//! 结果类型自己声明全部字段，映射里没给的同名列自动取。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const PostCard = struct { title: []const u8, owner: []const u8 };

/// 帖子卡片的映射：p 是任何位置上的 Post 引用（根、导航的元素），title 是同名列不用写
fn postCard(p: anytype) @TypeOf(.{ .owner = p.user().name }) {
    return .{ .owner = p.user().name };
}

const UserCard = struct { name: []const u8, company: ?[]const u8, posts: []const PostCard };

// suite.ts:2794 reuses and nests projections
test "视图：可以复用、嵌套，也能和 where 一起用在别的 select 里" {
    var env = try fixture.seeded();
    defer env.deinit();
    const u = refs.user;
    const up = u.posts().it;
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(UserCard, .{
        .company = u.company().name,
        .posts = u.posts().orderBy(.{up.id}).limit(1).toList(postCard(up)),
    }).toList(env.db, env.arena());
    const expected = [_]struct { []const u8, ?[]const u8, ?[2][]const u8 }{
        .{ "alice", "acme", .{ "orm tips", "alice" } },
        .{ "bob", "acme", .{ "orm_v2", "bob" } },
        .{ "carol", null, null },
    };
    for (expected, rows) |e, r| {
        try expectEqualStrings(e[0], r.name);
        if (e[1]) |c| try expectEqualStrings(c, r.company.?) else try expectEqual(null, r.company);
        if (e[2]) |card| {
            try expectEqual(1, r.posts.len);
            try expectEqualStrings(card[0], r.posts[0].title);
            try expectEqualStrings(card[1], r.posts[0].owner);
        } else try expectEqual(0, r.posts.len);
    }
    const p = refs.post;
    const cards = try chain.from(fixture.Post).where(.{p.id.eq(4)}).select(struct { title: []const u8, owner: []const u8, id: i64 }, postCard(p)).toList(env.db, env.arena());
    try expectEqual(1, cards.len);
    try expectEqualStrings("hello", cards[0].title);
    try expectEqualStrings("bob", cards[0].owner);
    try expectEqual(4, cards[0].id);
}
