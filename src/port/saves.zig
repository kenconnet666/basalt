//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 save, returnEntity, batch updates and write hooks 组（提交 817d60b）。
//! 聚合保存是 `chain.save(User, 值, include).execute(db, arena)`：值是匿名结构体（只写给了的字段），对多的子项是元组；
//! include 是结构体字面量（原版的 `posts: true` 是 `.posts = .{}`）；「没列进 include」「任意条件的关系不能保存」是编译错误。
//! 写列的策略是 `.columns(.not_null)` / `.columns(.null)`；batch 合并是一条 `UPDATE … FROM UNNEST(…)`。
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

const Comment = fixture.Comment;
const User = fixture.User;
const u = refs.user;
const dave_at = "2026-02-03T00:00:00.000Z";

fn dave() !struct { name: []const u8, age: ?i32, created_at: @import("../orm/orm.zig").DateTime, attrs: fixture.Attrs } {
    return .{ .name = "dave", .age = 40, .created_at = try @import("../orm/orm.zig").DateTime.parse(dave_at), .attrs = .{} };
}

fn postTitles(env: *fixture.Env, user_id: i64) ![]const []const u8 {
    const rows = try chain.from(Post).where(.{p.user_id.eq(user_id)}).orderBy(.{p.title}).select(struct { title: []const u8 }, .{}).toList(env.db, env.arena());
    const out = try env.arena().alloc([]const u8, rows.len);
    for (rows, out) |r, *o| o.* = r.title;
    return out;
}

// suite.ts:1434 saves a new parent together with its children
test "新的父行和它的子项一起保存" {
    var env = try fixture.seeded();
    defer env.deinit();
    const d = try dave();
    const saved = try chain.save(User, .{ .name = d.name, .age = d.age, .created_at = d.created_at, .attrs = d.attrs, .posts = .{
        .{ .title = "p1", .amount = "1.00" },
        .{ .title = "p2", .amount = "2.00" },
    } }, .{ .posts = .{} }).execute(env.db, env.arena());
    try expectEqualStrings("dave", saved.name);
    // 自增主键取回之后，子行的关联列自动设成它
    const titles = try postTitles(&env, saved.id);
    try expectEqual(2, titles.len);
    try expectEqualStrings("p1", titles[0]);
    try expectEqualStrings("p2", titles[1]);
}

// suite.ts:1460 updates only the given columns of an existing parent and deletes removed children
test "已有的父行只改给了的列，删掉列表里没有的子项" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    // 帖子 2 的评论跟着删（include 下一层）
    _ = try chain.insert(Comment).values(.{ .post_id = @as(i64, 2), .body = "bye" }).execute(db, arena);
    const saved = try chain.save(User, .{ .id = @as(i64, 1), .name = "alice2", .posts = .{.{ .id = @as(i64, 1), .title = "changed" }} }, .{
        .posts = .{ .removed = .delete, .include = .{ .comments = .{} } },
    }).execute(db, arena);
    // age 没给，保持 30；alice 的第 2 篇帖子不在列表里被删除；bob 的帖子不受影响
    try expectEqualStrings("alice2", saved.name);
    try expectEqual(30, saved.age.?);
    const posts = try chain.from(Post).orderBy(.{p.id}).select(struct { id: i64, title: []const u8 }, .{}).toList(db, arena);
    try expectEqual(3, posts.len);
    for ([_]struct { i64, []const u8 }{ .{ 1, "changed" }, .{ 3, "orm_v2" }, .{ 4, "hello" } }, posts) |e, r| {
        try expectEqual(e[0], r.id);
        try expectEqualStrings(e[1], r.title);
    }
    const c = refs.comment;
    try expectEqual(0, try chain.from(Comment).where(.{c.post_id.eq(2)}).count(db, arena));
    // 帖子 1 的评论不在输入里（comments 没出现）：不动
    try expectEqual(2, try chain.from(Comment).where(.{c.post_id.eq(1)}).count(db, arena));
}

// suite.ts:1500 refuses to guess what to do with removed children and unknown navigations
test "不替你猜移除的子项怎么办" {
    var env = try fixture.seeded();
    defer env.deinit();
    // user_id 不可空：没写 removed 又确实有要移除的帖子，报错而不是默认删除（另两条是编译错误，见 compile_errors.zig）
    try std.testing.expectError(error.RemovedChildrenNeedPolicy, chain.save(User, .{ .id = @as(i64, 1), .posts = .{.{ .id = @as(i64, 1) }} }, .{ .posts = .{} }).execute(env.db, env.arena()));
    // 什么都没改
    try expectEqual(4, try chain.from(Post).count(env.db, env.arena()));
}

// suite.ts:1519 matches children by a business key and keeps the rest
test "子项按业务键对上，其余的保留" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.save(User, .{ .id = @as(i64, 1), .posts = .{
        .{ .title = "orm tips", .amount = "99.00" },
        .{ .title = "fresh", .amount = "1.00" },
    } }, .{ .posts = .{ .key = .title, .removed = .keep } }).execute(db, arena);
    const posts = try chain.from(Post).where(.{p.user_id.eq(1)}).orderBy(.{p.id}).select(struct { id: i64, title: []const u8, amount: fixture.Amount }, .{}).toList(db, arena);
    try expectEqual(3, posts.len);
    for ([_]struct { i64, []const u8, []const u8 }{ .{ 1, "orm tips", "99" }, .{ 2, "sql 100%", "2000" }, .{ 5, "fresh", "1" } }, posts) |e, r| {
        try expectEqual(e[0], r.id);
        try expectEqualStrings(e[1], r.title);
        try std.testing.expect(r.amount.eql(try fixture.Amount.parse(e[2])));
    }
}

// suite.ts:1548 saves a many-to-one target first and nested children after the parent
test "多对一的目标先存，嵌套的子项在父行之后" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const d = try dave();
    const saved = try chain.save(User, .{
        .name = d.name,
        .age = d.age,
        .created_at = d.created_at,
        .attrs = d.attrs,
        .company = .{ .name = "initech" },
        .posts = .{.{ .title = "p1", .amount = "1.00", .comments = .{ .{ .body = "c1" }, .{ .body = "c2" } } }},
    }, .{ .company = .{}, .posts = .{ .include = .{ .comments = .{} } } }).execute(db, arena);
    const up = u.posts().it;
    const row = try chain.from(User).where(.{u.id.eq(saved.id)}).select(struct { company: ?[]const u8, posts: i64 }, .{
        .company = u.company().name,
        .posts = u.posts().where(.{up.comments().any(.{})}).count(),
    }).single(db, arena);
    try expectEqualStrings("initech", row.company.?);
    try expectEqual(1, row.posts);
    const c = refs.comment;
    try expectEqual(2, try chain.from(Comment).where(.{c.post().user_id.eq(saved.id)}).count(db, arena));
    // 多对一给 null：外键置空，公司本身不动
    _ = try chain.save(User, .{ .id = saved.id, .company = null }, .{ .company = .{} }).execute(db, arena);
    try expectEqual(null, (try chain.from(User).find(db, arena, saved.id)).?.company_id);
    try expectEqual(1, try chain.from(fixture.Company).where(.{refs.company.name.eq("initech")}).count(db, arena));
}

// suite.ts:1587 unlinks removed children whose foreign key is nullable
test "外键可空的子项被移除时只断开关联" {
    var env = try fixture.seeded();
    defer env.deinit();
    // bob 不在 acme 的员工列表里了：company_id 置空，人还在
    _ = try chain.save(fixture.Company, .{ .id = @as(i64, 1), .users = .{.{ .id = @as(i64, 1) }} }, .{ .users = .{} }).execute(env.db, env.arena());
    const users = try chain.from(User).orderBy(.{u.id}).select(struct { name: []const u8, company_id: ?i64 }, .{}).toList(env.db, env.arena());
    try expectEqual(1, users[0].company_id.?);
    try expectEqual(null, users[1].company_id);
    try expectEqual(null, users[2].company_id);
}

// suite.ts:1603 rolls the whole save back when a child fails
test "子项失败时整个保存回滚" {
    var env = try fixture.seeded();
    defer env.deinit();
    const d = try dave();
    // 第二个子行缺必填的标题：整个 save 在一个事务里，父行也不该留下
    const r = chain.save(User, .{ .name = d.name, .age = d.age, .created_at = d.created_at, .attrs = d.attrs, .posts = .{
        .{ .title = "ok", .amount = "1.00" },
        .{ .amount = "1.00" },
    } }, .{ .posts = .{} }).execute(env.db, env.arena());
    try std.testing.expect(std.meta.isError(r));
    try expectEqual(0, try chain.from(User).where(.{u.name.eq("dave")}).count(env.db, env.arena()));
}

// suite.ts:1622 removes a row with the children it owns
test "删一行和它拥有的子项" {
    var env = try fixture.seeded();
    defer env.deinit();
    try std.testing.expect(try chain.remove(Post, @as(i64, 1), .{ .comments = .{} }).execute(env.db, env.arena()));
    try std.testing.expect(!try chain.remove(Post, @as(i64, 1), .{}).execute(env.db, env.arena()));
    try expectEqual(0, try chain.from(Comment).count(env.db, env.arena()));
    try expectEqual(3, try chain.from(Post).count(env.db, env.arena()));
}

// suite.ts:1630 links many-to-many targets by key and saves the new ones
test "多对多：按主键连上已有的、保存新的" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const Role = fixture.Role;
    const admin = try chain.insert(Role).values(.{ .name = "admin" }).returnId(db, arena);
    const dev = try chain.insert(Role).values(.{ .name = "dev" }).returnId(db, arena);
    const r = refs.role;
    const ru = r.users().it;
    const Names = struct {
        const Row = struct { name: []const u8 };
        fn of(e: *fixture.Env) ![]Row {
            return chain.from(Role).where(.{r.users().any(.{ru.id.eq(1)})}).orderBy(.{r.name}).select(Row, .{}).toList(e.db, e.arena());
        }
    };
    _ = try chain.save(User, .{ .id = @as(i64, 1), .roles = .{ .{ .id = admin }, .{ .name = "ops" } } }, .{ .roles = .{} }).execute(db, arena);
    const after = try Names.of(&env);
    try expectEqual(2, after.len);
    try expectEqualStrings("admin", after[0].name);
    try expectEqualStrings("ops", after[1].name);
    // 默认只删中间表的行，角色本身还在
    _ = try chain.save(User, .{ .id = @as(i64, 1), .roles = .{.{ .id = dev }} }, .{ .roles = .{} }).execute(db, arena);
    const now = try Names.of(&env);
    try expectEqual(1, now.len);
    try expectEqualStrings("dev", now[0].name);
    try expectEqual(3, try chain.from(Role).count(db, arena));
    try expectEqual(1, try chain.from(fixture.UserRole).count(db, arena));
    // 删用户时沿 include 把中间表的行一起删掉
    _ = try chain.delete(Post).where(.{p.user_id.eq(1)}).execute(db, arena);
    _ = try chain.delete(Comment).all().execute(db, arena);
    try std.testing.expect(try chain.remove(User, @as(i64, 1), .{ .roles = .{} }).execute(db, arena));
    try expectEqual(0, try chain.from(fixture.UserRole).count(db, arena));
}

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

// suite.ts:1716 merges a batch of entity updates into one statement per written column set
test "一批实体更新合成每种列组合一条语句" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const users = try chain.from(User).orderBy(.{u.id}).toList(env.db, arena);
    for (users) |*x| {
        x.name = try std.ascii.allocUpperString(arena, x.name);
        x.age = if (x.id == 3) null else 50;
    }
    var rec: fixture.Recorder = .{ .db = env.db };
    // carol 的 age、company_id 是 null，不写：她单独一组
    try expectEqual(3, try chain.update(User).entities(users).columns(.not_null).batch().execute(&rec, arena));
    try expectEqual(2, rec.statements.items.len);
    const after = try chain.from(User).orderBy(.{u.id}).select(struct { name: []const u8, age: ?i32, company_id: ?i64 }, .{}).toList(env.db, arena);
    for ([_]struct { []const u8, ?i32, ?i64 }{ .{ "ALICE", 50, 1 }, .{ "BOB", 50, 1 }, .{ "CAROL", 17, null } }, after) |e, r| {
        try expectEqualStrings(e[0], r.name);
        try expectEqual(e[1], r.age);
        try expectEqual(e[2], r.company_id);
    }
}

// suite.ts:1746 writes only the columns the strategy picks
test "只写策略挑中的列" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const d = try dave();
    const insert = try chain.insert(User).values(.{ .name = d.name, .age = @as(?i32, null), .company_id = @as(?i64, null), .created_at = d.created_at, .attrs = d.attrs }).columns(.not_null).render(.postgres, arena);
    try std.testing.expect(std.mem.find(u8, insert.sql, "age") == null and std.mem.find(u8, insert.sql, "company_id") == null);
    var alice = (try chain.from(User).find(env.db, arena, 1)).?;
    // .null：只写值为 null 的列，name 不动
    alice.name = "ignored";
    alice.age = null;
    _ = try chain.update(User).entity(alice).columns(.null).execute(env.db, arena);
    const row = (try chain.from(User).find(env.db, arena, 1)).?;
    try expectEqualStrings("alice", row.name);
    try expectEqual(null, row.age);
}

// suite.ts:1763 updates and deletes through many-to-one navigations
test "经多对一导航更新和删除" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    // set 与条件里都用导航：帖子标题改成作者名
    try expectEqual(2, try chain.update(Post).set(.{ .title = p.user().name }).where(.{p.user().name.eq("bob")}).execute(db, arena));
    // LEFT JOIN 的语义：没有公司的 carol 也算「公司名为空」
    try expectEqual(1, try chain.update(User).set(.{ .age = @as(?i32, 99) }).where(.{u.company().name.isNull()}).execute(db, arena));
    // 两层导航：删掉 alice 帖子下的评论
    const c = refs.comment;
    try expectEqual(2, try chain.delete(Comment).where(.{c.post().user().name.eq("alice")}).execute(db, arena));
    const titles = try chain.from(Post).orderBy(.{p.id}).select(struct { title: []const u8 }, .{}).toList(db, arena);
    for ([_][]const u8{ "orm tips", "sql 100%", "bob", "bob" }, titles) |e, t| try expectEqualStrings(e, t.title);
    try expectEqual(99, (try chain.from(User).find(db, arena, 3)).?.age.?);
    try expectEqual(0, try chain.from(Comment).count(db, arena));
}

// suite.ts:1809 hands the rows before an update to interceptors that ask for them
test "声明了 audit_before 的钩子拿到改之前的整行" {
    var env = try fixture.seeded();
    defer env.deinit();
    const BeforeAudit = struct {
        seen: *std.ArrayList([]const u8),
        pub const audit_before = true;
        pub fn onWrite(self: @This(), _: anytype, ev: chain.WriteEvent) !void {
            if (ev.kind == .insert) return;
            if (std.mem.eql(u8, ev.table, "t_post")) {
                for (try ev.beforeRows(Post)) |row| try self.seen.append(ev.arena, row.title);
            } else for (try ev.beforeRows(Comment)) |row| try self.seen.append(ev.arena, row.body);
        }
    };
    var seen: std.ArrayList([]const u8) = .empty;
    const db = env.db.with(BeforeAudit{ .seen = &seen });
    _ = try chain.update(Post).set(.{ .title = "x" }).where(.{p.user_id.eq(1)}).execute(db, env.arena());
    _ = try chain.delete(Comment).where(.{refs.comment.body.eq("nice")}).execute(db, env.arena());
    std.mem.sort([]const u8, seen.items[0..2], {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    try expectEqual(3, seen.items.len);
    try expectEqualStrings("orm tips", seen.items[0]);
    try expectEqualStrings("sql 100%", seen.items[1]);
    try expectEqualStrings("nice", seen.items[2]);
}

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
