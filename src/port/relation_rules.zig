//! 移植自 easy-query-ts `packages/test/test/relation-filter.test.ts`、`relation-on.test.ts`、`relation-options.test.ts`
//! （提交 817d60b）：关系上固定的条件、任意条件的关系、关系的选项。三个文件都是「关系怎么声明」，放在一起。
//! 和原版的不同：选项写成 `orm.one(…).with(.{ .where = .{…}, .required = true, .without = .{.soft_delete} })`；
//! relation-filter 原版另写一份 schema，这边是 fixture 的 User 上的 rich_posts 和 acme；
//! 逗号分隔的列用 `inCsv`（PG 的 STRING_TO_ARRAY）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Name = struct { name: []const u8 };

fn expectNames(expected: []const []const u8, rows: anytype) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.name);
}

// relation-filter.test.ts:24 一对多：count、any、toList 都只算满足条件的子项；之后的 where 叠加在上面
test "关系上的条件（一对多）：count、any、toList 只算满足的子项，之后的 where 叠加" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const u = refs.user;
    const rp = u.rich_posts().it;
    const rows = try chain.from(fixture.User).where(.{u.posts().any(.{})}).orderBy(.{u.id}).select(struct { name: []const u8, all: i64, big: i64, titles: []const struct { title: []const u8 }, big_orm: i64 }, .{
        .all = u.posts().count(),
        .big = u.rich_posts().count(),
        .titles = u.rich_posts().toList(.{}),
        .big_orm = u.rich_posts().where(.{rp.title.startsWith("orm")}).count(),
    }).toList(db, arena);
    try expectNames(&.{ "alice", "bob" }, rows);
    try expectEqual(2, rows[0].all);
    try expectEqual(1, rows[0].big);
    try expectEqual(1, rows[0].titles.len);
    try expectEqualStrings("sql 100%", rows[0].titles[0].title);
    try expectEqual(0, rows[0].big_orm);
    try expectEqual(2, rows[1].all);
    try expectEqual(0, rows[1].big);
    try expectEqual(0, rows[1].titles.len);
    try expectNames(&.{"alice"}, try chain.from(fixture.User).where(.{u.rich_posts().any(.{})}).select(Name, .{}).toList(db, arena));
}

// relation-filter.test.ts:49 多对一：条件写进 JOIN 的 ON，不满足时导航为空（不把主表的行过滤掉）
test "关系上的条件（多对一）：写进 JOIN 的 ON，不满足时导航为空" {
    var env = try fixture.seeded();
    defer env.deinit();
    const u = refs.user;
    const q = chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, company: ?[]const u8 }, .{ .company = u.acme().name });
    const rows = try q.toList(env.db, env.arena());
    try expectNames(&.{ "alice", "bob", "carol" }, rows);
    try expectEqualStrings("acme", rows[0].company.?);
    try expectEqualStrings("acme", rows[1].company.?);
    try expectEqual(null, rows[2].company);
    const st = try q.render(.postgres, env.arena());
    try expect(std.mem.find(u8, st.sql, "LEFT JOIN t_company t1 ON t1.id = t0.company_id AND t1.name = 'acme'") != null);
}

/// relation-on.test.ts 的数据：读者按逗号分隔存书号，部门按路径存树
fn openOn() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const books = [_]fixture.CsvBook{ .{ .id = 1, .title = "b1" }, .{ .id = 2, .title = "b2" }, .{ .id = 3, .title = "b3" } };
    _ = try chain.insert(fixture.CsvBook).values(@as([]const fixture.CsvBook, &books)).execute(db, arena);
    const readers = [_]fixture.Reader{ .{ .id = 1, .name = "ann", .book_ids = "1,3" }, .{ .id = 2, .name = "ben", .book_ids = "2" }, .{ .id = 3, .name = "cat", .book_ids = "" } };
    _ = try chain.insert(fixture.Reader).values(@as([]const fixture.Reader, &readers)).execute(db, arena);
    const depts = [_]fixture.PathDept{
        .{ .id = 1, .path = "/1/", .name = "root" },
        .{ .id = 2, .path = "/1/2/", .name = "dev" },
        .{ .id = 3, .path = "/1/2/3/", .name = "web" },
        .{ .id = 4, .path = "/4/", .name = "other" },
    };
    _ = try chain.insert(fixture.PathDept).values(@as([]const fixture.PathDept, &depts)).execute(db, arena);
    return env;
}

// relation-on.test.ts:66 逗号分隔列：两边都能查、能数、能拼成对象树
test "任意条件：逗号分隔列，两边都能查、能数、能拼成对象树" {
    var env = try openOn();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const r = refs.reader;
    const rb = r.books().it;
    const readers = try chain.from(fixture.Reader).orderBy(.{r.id}).select(struct { name: []const u8, count: i64, titles: []const struct { title: []const u8 } }, .{
        .count = r.books().count(),
        .titles = r.books().orderBy(.{rb.id}).toList(.{}),
    }).toList(db, arena);
    try expectNames(&.{ "ann", "ben", "cat" }, readers);
    for ([_][]const []const u8{ &.{ "b1", "b3" }, &.{"b2"}, &.{} }, readers) |want, got| {
        try expectEqual(@as(i64, @intCast(want.len)), got.count);
        try expectEqual(want.len, got.titles.len);
        for (want, got.titles) |w, t| try expectEqualStrings(w, t.title);
    }
    const b = refs.csv_book;
    const br = b.readers().it;
    const popular = try chain.from(fixture.CsvBook).where(.{b.readers().any(.{br.name.eq("ann")})}).orderBy(.{b.id}).select(struct { title: []const u8 }, .{}).toList(db, arena);
    try expectEqual(2, popular.len);
    try expectEqualStrings("b1", popular[0].title);
    try expectEqualStrings("b3", popular[1].title);
}

// relation-on.test.ts:91 路径左匹配：全部下级与上级
test "任意条件：路径左匹配，全部下级与上级" {
    var env = try openOn();
    defer env.deinit();
    const d = refs.path_dept;
    const dc = d.descendants().it;
    const rows = try chain.from(fixture.PathDept).orderBy(.{d.id}).select(struct { name: []const u8, below: []const Name, parent: ?[]const u8 }, .{
        .below = d.descendants().orderBy(.{dc.id}).toList(.{}),
        .parent = d.parent().name,
    }).toList(env.db, env.arena());
    try expectNames(&.{ "root", "dev", "web", "other" }, rows);
    try expectNames(&.{ "dev", "web" }, rows[0].below);
    try expectNames(&.{"web"}, rows[1].below);
    try expectEqual(0, rows[2].below.len);
    try expectEqual(0, rows[3].below.len);
    try expectEqual(null, rows[0].parent);
    try expectEqualStrings("root", rows[1].parent.?);
    try expectEqualStrings("dev", rows[2].parent.?);
    try expectEqual(null, rows[3].parent);
}

/// relation-options.test.ts 的数据：机构 gone 已删除；b 的编码是空串、c 的是一个空格；有一个编码是空串的徽章
fn openOptions() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const orgs = [_]fixture.Org{ .{ .id = 1, .name = "live", .deleted = false }, .{ .id = 2, .name = "gone", .deleted = true } };
    _ = try chain.insert(fixture.Org).values(@as([]const fixture.Org, &orgs)).execute(db, arena);
    const staff = [_]fixture.Staff{
        .{ .id = 1, .name = "a", .org_id = 1, .code = "S1" },
        .{ .id = 2, .name = "b", .org_id = 2, .code = "" },
        .{ .id = 3, .name = "c", .org_id = null, .code = " " },
    };
    _ = try chain.insert(fixture.Staff).values(@as([]const fixture.Staff, &staff)).execute(db, arena);
    const badges = [_]fixture.StaffBadge{ .{ .id = 1, .staff_code = "S1", .label = "gold" }, .{ .id = 2, .staff_code = "", .label = "orphan" } };
    _ = try chain.insert(fixture.StaffBadge).values(@as([]const fixture.StaffBadge, &badges)).execute(db, arena);
    return env;
}

// relation-options.test.ts:75 required：INNER JOIN，没有目标的行被过滤，列的类型不可空
test "required：INNER JOIN，没有目标的行被过滤，列不可空" {
    var env = try openOptions();
    defer env.deinit();
    const s = refs.staff;
    // 字段声明成非可空：required 的导航列不可空（编译期检查放行）
    const q = chain.from(fixture.Staff).orderBy(.{s.id}).select(struct { name: []const u8, org: []const u8 }, .{ .org = s.required_org().name });
    const st = try q.render(.postgres, env.arena());
    try expect(std.mem.find(u8, st.sql, "INNER JOIN t_org t1 ON") != null);
    // b 的机构已逻辑删除、c 没有机构：都被内连接过滤掉
    const rows = try q.toList(env.db, env.arena());
    try expectNames(&.{"a"}, rows);
    try expectEqualStrings("live", rows[0].org);
}

// relation-options.test.ts:89 关系上的拦截器开关：已删除的机构也能显示
test "关系上关掉软删除：已删除的机构也能显示" {
    var env = try openOptions();
    defer env.deinit();
    const s = refs.staff;
    const rows = try chain.from(fixture.Staff).orderBy(.{s.id}).select(struct { name: []const u8, org: ?[]const u8, any: ?[]const u8 }, .{ .org = s.org().name, .any = s.any_org().name }).toList(env.db, env.arena());
    try expectNames(&.{ "a", "b", "c" }, rows);
    try expectEqualStrings("live", rows[0].org.?);
    try expectEqualStrings("live", rows[0].any.?);
    try expectEqual(null, rows[1].org);
    try expectEqualStrings("gone", rows[1].any.?);
    try expectEqual(null, rows[2].org);
    try expectEqual(null, rows[2].any);
}

// relation-options.test.ts:103 关联键是空串、全空白的行不去查子项
test "关联键是空串、全空白的行不去查子项" {
    var env = try openOptions();
    defer env.deinit();
    var rec: fixture.Recorder = .{ .db = env.db };
    const s = refs.staff;
    const rows = try chain.from(fixture.Staff).orderBy(.{s.id}).select(struct { name: []const u8, badges: []const struct { label: []const u8 } }, .{ .badges = s.badges().toList(.{}) }).toList(&rec, env.arena());
    try expectNames(&.{ "a", "b", "c" }, rows);
    try expectEqual(1, rows[0].badges.len);
    try expectEqualStrings("gold", rows[0].badges[0].label);
    try expectEqual(0, rows[1].badges.len);
    try expectEqual(0, rows[2].badges.len);
    // 第二条查询只带了 S1
    try expectEqual(2, rec.params.items.len);
    try std.testing.expectEqualDeep(@as([]const orm.Value, &.{.{ .list = &.{.{ .text = "S1" }} }}), rec.params.items[1]);
}
