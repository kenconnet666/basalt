//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 save, returnEntity, batch updates and write hooks 组（提交 817d60b）。
//! 聚合保存、batch 合并、写列的策略、改之前的整行在 P4。
//! 和原版的不同：写入后的审计是执行器上下文类型上的 onWrite 钩子（用户定），不是 Db 上的拦截器。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Post = fixture.Post;
const p = refs.post;

// suite.ts:1666 returns the whole inserted row
test "returnEntity 返回插入的整行" {
    var env = try fixture.seeded();
    defer env.deinit();
    const post = try chain.insert(Post).values(.{ .user_id = @as(i64, 1), .title = "ret", .amount = "5.00" }).returnEntity(env.db, env.arena());
    try expect(post.id > 0);
    try expectEqualStrings("ret", post.title);
    try expect(post.amount.eql(try fixture.Amount.parse("5")));
}

// suite.ts:1675 returns database defaults and client defaults of an inserted row
test "returnEntity 带回库里的默认值和规则填的值" {
    var env = try fixture.seeded();
    defer env.deinit();
    const doc = try chain.insert(fixture.Doc).values(.{ .title = "t", .created_by = "x", .secret = fixture.Secret{ .text = "hush" } }).returnEntity(env.db, env.arena());
    // status 是库里的默认值，token 是 on_insert，version 是乐观锁的初值，deleted 是软删除标记的初值，secret 已经解密
    try expectEqual(fixture.DocStatus.draft, doc.status);
    try expectEqualStrings("tok", doc.token);
    try expectEqual(0, doc.version);
    try expectEqual(false, doc.deleted);
    try expectEqualStrings("hush", doc.secret.text);
}

// suite.ts:1692 updates a batch of entities by primary key
test "按主键更新一批实体" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const rows = try chain.from(Post).orderBy(.{p.id}).toList(db, arena);
    for (rows) |*r| r.title = try std.ascii.allocUpperString(arena, r.title);
    try expectEqual(4, try chain.update(Post).entities(rows).execute(db, arena));
    const after = try chain.from(Post).orderBy(.{p.id}).toList(db, arena);
    for ([_][]const u8{ "ORM TIPS", "SQL 100%", "ORM_V2", "HELLO" }, after) |t, r| try expectEqualStrings(t, r.title);
}

/// 审计：每次写入后记一条 `种类:表:行数`
const Audit = struct {
    events: *std.ArrayList([]const u8),
    arena: std.mem.Allocator,

    pub fn onWrite(ctx: Audit, db: anytype, ev: chain.WriteEvent) !void {
        _ = db;
        try ctx.events.append(ctx.arena, try ctx.arena.print("{t}:{s}:{d}", .{ ev.kind, ev.table, ev.affected }));
    }
};

const Veto = struct {
    pub fn onWrite(_: Veto, db: anytype, ev: chain.WriteEvent) !void {
        _ = db;
        _ = ev;
        return error.Vetoed;
    }
};

// suite.ts:1837 notifies afterWrite interceptors after every write
test "每次写入后调用审计钩子；钩子报错时写入所在的事务回滚" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var events: std.ArrayList([]const u8) = .empty;
    const db = env.db.with(Audit{ .events = &events, .arena = arena });
    _ = try chain.insert(fixture.Company).values(.{ .name = "initech" }).execute(db, arena);
    _ = try chain.update(Post).set(.{ .title = "x" }).where(.{p.user_id.eq(1)}).execute(db, arena);
    _ = try chain.delete(fixture.Comment).where(.{refs.comment.id.eq(1)}).execute(db, arena);
    _ = try chain.insert(fixture.Company).values(.{ .name = "umbrella" }).returnId(db, arena);
    const expected = [_][]const u8{ "insert:t_company:1", "update:t_post:2", "delete:t_comment:1", "insert:t_company:1" };
    try expectEqual(expected.len, events.items.len);
    for (expected, events.items) |e, a| try expectEqualStrings(e, a);
    {
        var tx = try env.db.begin();
        defer tx.end();
        try std.testing.expectError(error.Vetoed, chain.insert(fixture.Company).values(.{ .name = "vetoed" }).execute(tx.with(Veto{}), arena));
    }
    try expectEqual(0, try chain.from(fixture.Company).where(.{refs.company.name.eq("vetoed")}).count(env.db, arena));
}
