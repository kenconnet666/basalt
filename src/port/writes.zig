//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 writes 组（提交 817d60b）。
//! 和原版的不同：事务是 `db.begin()` + `defer tx.end()`（没有闭包，用户定）；`tx.lock(User, id)` 是查询链上的
//! `forUpdate().find(…)`，返回 null 就是「这行不存在」。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const postgres = @import("../orm/postgres.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const User = fixture.User;
const Post = fixture.Post;
const Comment = fixture.Comment;
const u = refs.user;
const p = refs.post;

fn userAge(env: *fixture.Env, id: i64) !?i32 {
    return (try chain.from(User).find(env.db, env.arena(), id)).?.age;
}

// suite.ts:389 updates with expressions and conditions
test "用表达式更新，带条件" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    try expectEqual(1, try chain.update(User).set(.{ .age = u.age.plus(1), .name = "alice2" }).where(.{u.name.eq("alice")}).execute(db, arena));
    const alice = (try chain.from(User).find(db, arena, 1)).?;
    try expectEqual(31, alice.age);
    try expectEqualStrings("alice2", alice.name);
}

// suite.ts:405 updates and deletes through many-navigation subqueries
test "更新、删除的条件里用一对多的子查询" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const up = u.posts().it;
    try expectEqual(1, try chain.update(User).set(.{ .age = @as(i32, 99) }).where(.{u.posts().any(.{up.amount.gt("1000")})}).execute(db, arena));
    try expectEqual(2, try chain.delete(Post).where(.{p.title.startsWith("orm")}).execute(db, arena));
    try expectEqual(2, try chain.from(Post).count(db, arena));
}

// suite.ts:425 updates a whole row by primary key
test "按主键整行更新：JSON 列一起写，没改的列不变" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const alice = (try chain.from(User).where(.{u.name.eq("alice")}).first(db, arena)).?;
    var changed = alice;
    changed.name = "alice2";
    changed.attrs = .{ .tags = &.{"x"} };
    try expectEqual(1, try chain.update(User).entity(changed).execute(db, arena));
    const after = (try chain.from(User).find(db, arena, alice.id)).?;
    try expectEqualStrings("alice2", after.name);
    try expectEqual(1, after.attrs.tags.len);
    try expectEqualStrings("x", after.attrs.tags[0]);
    try expectEqual(alice.created_at, after.created_at);
}

// suite.ts:447 updates and deletes in batches with orderBy().limit(n)
test "分批改、分批删：orderBy + limit" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    // 只改 id 最大的一行
    try expectEqual(1, try chain.update(Post).set(.{ .title = "last" }).where(.{p.id.gt(0)}).orderBy(.{p.id.desc()}).limit(1).execute(db, arena));
    const rows = try chain.from(Post).orderBy(.{p.id}).select(struct { id: i64, title: []const u8 }, .{}).toList(db, arena);
    try expectEqual(4, rows[3].id);
    try expectEqualStrings("last", rows[3].title);
    try expectEqualStrings("orm_v2", rows[2].title);
    // 分批删：每批两行，直到删完
    var batches: u32 = 0;
    while (try chain.delete(Post).where(.{p.id.gt(0)}).orderBy(.{p.id}).limit(2).execute(db, arena) > 0) batches += 1;
    try expectEqual(2, batches);
    try expectEqual(0, try chain.from(Post).count(db, arena));
}

// suite.ts:591 expectRows throws its error and rolls back when the update hits another number of rows
test "expectRows：改到的行数不对就返回给的错误，事务回滚" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.update(User).set(.{ .age = @as(?i32, 7) }).where(.{u.id.eq(1)}).expectRows(1, error.AlreadyHandled).execute(&tx, arena);
        try tx.commit();
    }
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.update(User).set(.{ .age = @as(?i32, 8) }).where(.{u.id.eq(1)}).execute(&tx, arena);
        try std.testing.expectError(error.AlreadyHandled, chain.update(User).set(.{ .age = @as(?i32, 9) }).where(.{u.id.eq(-1)}).expectRows(1, error.AlreadyHandled).execute(&tx, arena));
        // 不提交：end() 回滚
    }
    try expectEqual(7, (try userAge(&env, 1)).?);
}

// suite.ts:485 deletes everything only with all()
test "写了 all() 才删整张表" {
    var env = try fixture.seeded();
    defer env.deinit();
    try std.testing.expectError(error.UnconditionalWrite, chain.delete(Comment).execute(env.db, env.arena()));
    try expectEqual(2, try chain.delete(Comment).all().execute(env.db, env.arena()));
}

// suite.ts:490 commits and rolls back transactions
test "事务提交；没提交就回滚" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    {
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.update(User).set(.{ .age = @as(i32, 1) }).where(.{u.id.eq(1)}).execute(&tx, arena);
        try tx.commit();
    }
    {
        // 原版在闭包里抛错；这边是没提交就离开作用域
        var tx = try db.begin();
        defer tx.end();
        _ = try chain.update(User).set(.{ .age = @as(i32, 2) }).where(.{u.id.eq(1)}).execute(&tx, arena);
    }
    try expectEqual(1, try userAge(&env, 1));
}

/// 并发的「读-改-写」：锁住第 1 行，等一会儿，再把 age 加一。不锁的话三个事务读到同一个值，结果只加 1
const Bump = struct {
    db: *postgres.Db,
    by_find: bool,
    err: ?anyerror = null,

    fn run(b: *Bump) void {
        b.bump() catch |e| {
            b.err = e;
        };
    }

    fn bump(b: *Bump) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tx = try b.db.begin();
        defer tx.end();
        const row = if (b.by_find)
            (try chain.from(User).forUpdate().find(&tx, arena, 1)).?
        else
            (try chain.from(User).where(.{u.id.eq(1)}).forUpdate().first(&tx, arena)).?;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        _ = try chain.update(User).set(.{ .age = (row.age orelse 0) + 1 }).where(.{u.id.eq(1)}).execute(&tx, arena);
        try tx.commit();
    }
};

fn bumpThree(db: *postgres.Db, by_find: bool) !void {
    var bumps = [_]Bump{ .{ .db = db, .by_find = by_find }, .{ .db = db, .by_find = by_find }, .{ .db = db, .by_find = by_find } };
    const io = std.testing.io;
    var g: std.Io.Group = .init;
    for (&bumps) |*b| try g.concurrent(io, Bump.run, .{b});
    try g.await(io);
    for (bumps) |b| if (b.err) |e| return e;
}

// suite.ts:521 serializes concurrent transactions that lock the same row
test "锁同一行的并发事务一个一个来" {
    var env = try fixture.seeded();
    defer env.deinit();
    try bumpThree(env.db, false);
    try expectEqual(33, try userAge(&env, 1));
}

// suite.ts:549 lock() serializes read-modify-write on the same row and reports whether it exists
test "按主键锁一行（forUpdate().find）串行化读-改-写，没有这行是 null" {
    var env = try fixture.seeded();
    defer env.deinit();
    try bumpThree(env.db, true);
    try expectEqual(33, try userAge(&env, 1));
    var tx = try env.db.begin();
    defer tx.end();
    try expectEqual(null, try chain.from(User).forUpdate().find(&tx, env.arena(), -1));
}
