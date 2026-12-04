//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 streaming, cancellation and transactions 组（提交 817d60b）。
//! 流式读取、只读事务、取消在 P6。
//! 和原版的不同：保存点是 `tx.begin()`（没有闭包）；嵌套事务不接受隔离级别参数那一句不移植（这边没有这个参数）；
//! 已经结束的事务再调 `end()` 什么也不做（原版是再 rollback 什么也不做；这边的 rollback 会报 TransactionClosed）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Post = fixture.Post;
const p = refs.post;

fn add(db: anytype, arena: std.mem.Allocator, title: []const u8) !void {
    _ = try chain.insert(Post).values(.{ .user_id = @as(i64, 1), .title = title, .amount = "1.00" }).execute(db, arena);
}

fn titles(env: *fixture.Env, prefix: []const u8) ![]const []const u8 {
    const rows = try chain.from(Post).where(.{p.title.startsWith(prefix)}).orderBy(.{p.title}).toList(env.db, env.arena());
    const out = try env.arena().alloc([]const u8, rows.len);
    for (out, rows) |*o, r| o.* = r.title;
    return out;
}

fn expectTitles(expected: []const []const u8, actual: []const []const u8) !void {
    try expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try expectEqualStrings(e, a);
}

// suite.ts:2670 rolls back only the savepoint when a nested transaction fails
test "嵌套事务（保存点）失败只回滚它自己；外层回滚时成功的嵌套事务一起回滚" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    {
        var tx = try env.db.begin();
        defer tx.end();
        try add(&tx, arena, "tx-a");
        {
            var inner = try tx.begin();
            defer inner.end();
            try add(&inner, arena, "tx-b");
        }
        {
            var inner = try tx.begin();
            defer inner.end();
            try add(&inner, arena, "tx-c");
            try inner.commit();
        }
        try tx.commit();
    }
    try expectTitles(&.{ "tx-a", "tx-c" }, try titles(&env, "tx-"));
    {
        var tx = try env.db.begin();
        defer tx.end();
        {
            var inner = try tx.begin();
            defer inner.end();
            try add(&inner, arena, "tx-d");
            try inner.commit();
        }
    }
    try expectTitles(&.{ "tx-a", "tx-c" }, try titles(&env, "tx-"));
}

// suite.ts:2722 begins a transaction manually and rolls back unless committed
test "手动开事务，没提交就回滚；结束了的事务不能再提交" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    {
        var tx = try env.db.begin();
        defer tx.end();
        try add(&tx, arena, "manual-1");
        try tx.commit();
    }
    try expectEqual(1, (try titles(&env, "manual-")).len);
    {
        var tx = try env.db.begin();
        defer tx.end();
        try add(&tx, arena, "manual-2");
    }
    try expectEqual(1, (try titles(&env, "manual-")).len);
    var tx = try env.db.begin();
    try add(&tx, arena, "manual-3");
    try tx.rollback();
    tx.end();
    try std.testing.expectError(error.TransactionClosed, tx.commit());
    try expectEqual(1, (try titles(&env, "manual-")).len);
}
