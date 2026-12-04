//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 upsert and interceptors 组和 windows and per-parent limits 组（提交 817d60b）。
//! 和原版的不同：原版把拦截器挂在 Db 上，这边规则写在实体上（用户定），用的是 fixture 里同一组表的另一组实体
//! （`Adults*` 的 data_scope、`Filled*` 的 on_insert / on_update）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Name = struct { name: []const u8 };

// suite.ts:623 merges only when the condition on the current and incoming rows holds
test "upsert 的 onlyIf：现有的行和要插入的值满足条件才覆盖" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const u = refs.user;
    const alice = try chain.from(fixture.User).where(.{u.name.eq("alice")}).single(db, arena);
    const Upsert = struct {
        fn run(d: anytype, a: std.mem.Allocator, base: fixture.User, name: []const u8, age: i32) !u64 {
            var row = base;
            row.name = name;
            row.age = age;
            return chain.insert(fixture.User).values(.{ .id = row.id, .name = row.name, .age = row.age, .company_id = row.company_id, .attrs = row.attrs, .created_at = row.created_at })
                .onConflict(.{u.id}).merge(.{ u.name, u.age }).onlyIf(.{u.age.lt(chain.excluded(u.age))}).execute(d, a);
        }
    };
    // 新行的 age 不比现有的大：不更新
    _ = try Upsert.run(db, arena, alice, "older", 20);
    const same = (try chain.from(fixture.User).find(db, arena, alice.id)).?;
    try std.testing.expectEqualStrings("alice", same.name);
    try std.testing.expectEqual(30, same.age.?);
    _ = try Upsert.run(db, arena, alice, "alice2", 31);
    const after = (try chain.from(fixture.User).find(db, arena, alice.id)).?;
    try std.testing.expectEqualStrings("alice2", after.name);
    try std.testing.expectEqual(31, after.age.?);
    const st = try chain.insert(fixture.User).values(.{ .id = @as(i64, 1), .name = "x", .age = @as(?i32, 1), .company_id = @as(?i64, null), .attrs = fixture.Attrs{}, .created_at = alice.created_at })
        .onConflict(.{u.id}).merge(.{ u.name, u.age }).onlyIf(.{u.age.lt(chain.excluded(u.age))}).render(.postgres, arena);
    try std.testing.expectEqualStrings("INSERT INTO t_user AS t0 (id, name, age, company_id, attrs, created_at) VALUES ($1, $2, $3, $4, $5, $6)" ++
        " ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, age = EXCLUDED.age WHERE t0.age < EXCLUDED.age RETURNING id", st.sql);
}

// suite.ts:649 upserts by merging, defaulting the merged columns, and ignoring
test "upsert：覆盖给出的列、不给列时覆盖插入的全部列、冲突时什么都不做" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const c = refs.company;
    _ = try chain.insert(fixture.Company).values(.{ .id = @as(i64, 1), .name = "acme2" }).onConflict(.{c.id}).merge(.{c.name}).execute(db, arena);
    _ = try chain.insert(fixture.Company).values(.{ .id = @as(i64, 2), .name = "globex2" }).onConflict(.{c.id}).merge(.{}).execute(db, arena);
    _ = try chain.insert(fixture.Company).values(.{ .id = @as(i64, 1), .name = "ignored" }).onConflict(.{c.id}).ignore().execute(db, arena);
    const names = try chain.from(fixture.Company).orderBy(.{c.id}).select(Name, .{}).toList(db, arena);
    try expectEqual(2, names.len);
    try expectEqualStrings("acme2", names[0].name);
    try expectEqualStrings("globex2", names[1].name);
}

// suite.ts:677 applies filters to the root, joins, subqueries, toList and writes
test "实体上的过滤条件加在根表、JOIN 的 ON、子查询、toList 和写入上" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const AU = fixture.AdultsUser;
    try expectEqual(1, try chain.from(AU).count(db, arena));
    try expectEqual(3, try chain.from(AU).without(.data_scope).count(db, arena));
    // LEFT JOIN 的条件进 ON：帖子都在，bob 的帖子作者是 null
    const ap = refs.adults_post;
    const authors = try chain.from(fixture.AdultsPost).orderBy(.{ap.id}).select(struct { author: ?[]const u8 }, .{ .author = ap.user().name }).toList(db, arena);
    try expectEqual(4, authors.len);
    try expectEqualStrings("alice", authors[0].author.?);
    try expectEqualStrings("alice", authors[1].author.?);
    try expectEqual(null, authors[2].author);
    try expectEqual(null, authors[3].author);
    const ac = refs.adults_company;
    const companies = try chain.from(fixture.AdultsCompany).orderBy(.{ac.id}).select(struct { n: i64, users: []const Name }, .{
        .n = ac.users().count(),
        .users = ac.users().toList(.{}),
    }).toList(db, arena);
    try expectEqual(2, companies.len);
    try expectEqual(1, companies[0].n);
    try expectEqual(1, companies[0].users.len);
    try expectEqualStrings("alice", companies[0].users[0].name);
    try expectEqual(0, companies[1].n);
    try expectEqual(0, companies[1].users.len);
    try expectEqual(1, try chain.update(AU).set(.{ .age = @as(i32, 50) }).all().execute(db, arena));
    const bob = (try chain.from(fixture.User).where(.{refs.user.name.eq("bob")}).first(db, arena)).?;
    try expectEqual(null, bob.age);
}

// suite.ts:718 fills values before insert and update
test "插入、更新前按实体的规则填值" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(fixture.FilledUser).values(.{ .name = "dave", .attrs = fixture.Attrs{}, .created_at = orm.DateTime.fromUnixMillis(0) }).execute(db, arena);
    try expectEqual(1, (try chain.from(fixture.User).where(.{refs.user.name.eq("dave")}).first(db, arena)).?.age);
    _ = try chain.update(fixture.FilledPost).set(.{ .amount = "9.00" }).where(.{refs.filled_post.id.eq(1)}).execute(db, arena);
    try expectEqualStrings("touched", (try chain.from(fixture.Post).find(db, arena, 1)).?.title);
}

// suite.ts:762 computes row numbers, running totals, lag and global counts
test "窗口函数：行号、累计（帧）、前一行、整体计数" {
    var env = try fixture.seeded();
    defer env.deinit();
    const p = refs.post;
    const rows = try chain.from(fixture.Post).orderBy(.{p.id}).select(struct { id: i64, rn: i64, running: ?fixture.Amount, prev: ?[]const u8, total: i64 }, .{
        .rn = chain.rowNumber().over(.{p.user_id}, .{p.id.desc()}),
        .running = p.amount.sum().over(.{p.user_id}, .{p.id}).rows(.unbounded_preceding, .current_row),
        .prev = chain.lag(p.title, 1).over(.{}, .{p.id}),
        .total = chain.count().over(.{}, .{}),
    }).toList(env.db, env.arena());
    const expected = [_]struct { i64, i64, []const u8, ?[]const u8, i64 }{
        .{ 1, 2, "10.5", null, 4 },
        .{ 2, 1, "2010.5", "orm tips", 4 },
        .{ 3, 2, "1.25", "sql 100%", 4 },
        .{ 4, 1, "4.25", "orm_v2", 4 },
    };
    for (expected, rows) |e, r| {
        try expectEqual(e[0], r.id);
        try expectEqual(e[1], r.rn);
        try std.testing.expect(r.running.?.eql(try fixture.Amount.parse(e[2])));
        if (e[3]) |prev| try expectEqualStrings(prev, r.prev.?) else try expectEqual(null, r.prev);
        try expectEqual(e[4], r.total);
    }
}

// suite.ts:792 takes the first row and the top n per parent
test "每个父项的第一条和前 n 条" {
    var env = try fixture.seeded();
    defer env.deinit();
    const u = refs.user;
    const up = u.posts().it;
    const Title = struct { title: []const u8 };
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, latest: ?Title, top: []const Title }, .{
        .latest = u.posts().orderBy(.{up.id.desc()}).first(.{}),
        .top = u.posts().orderBy(.{up.amount.desc()}).limit(1).toList(.{}),
    }).toList(env.db, env.arena());
    try expectEqual(3, rows.len);
    try expectEqualStrings("sql 100%", rows[0].latest.?.title);
    try expectEqualStrings("sql 100%", rows[0].top[0].title);
    try expectEqualStrings("hello", rows[1].latest.?.title);
    try expectEqualStrings("hello", rows[1].top[0].title);
    try expectEqual(null, rows[2].latest);
    try expectEqual(0, rows[2].top.len);
}
