//! 移植自 easy-query-ts（提交 817d60b）：按表单筛选（`test/test/filter-by.test.ts`）、官方 search 的参数约定（`search.test.ts`）、
//! 深分页倒序取、派生表条件穿透（`performance.test.ts`）。
//! 和原版的不同：filterBy 的 spec 里同名列写比较方式 `.title = .starts_with`，别的写 `chain.by(.ge, p.amount)`（原版 like 是包含，
//! 这边写 .contains）；不同名的键不写列是编译错误（compile_errors.zig）。search 请求从查询串解析，变成 table() 的条件树；
//! PG 里 NULL 升序排在最后（SQLite 是最前），按 age 升序的分页结果和原版不同。
//! 深分页的门槛是执行器上下文类型上的 `pub const reverse_page_after = n;`（和 max_rows 一处）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const PostForm = struct {
    title: ?[]const u8 = null,
    min_amount: ?[]const u8 = null,
    author: ?[]const u8 = null,
    keyword: ?[]const u8 = null,
    ids: []const i64 = &.{},
};

fn titles(env: *fixture.Env, form: PostForm) ![]const []const u8 {
    const p = refs.post;
    const rows = try chain.from(fixture.Post).filterBy(form, .{
        .title = .starts_with,
        .min_amount = chain.by(.ge, p.amount),
        .author = chain.by(.eq, p.user().name),
        .keyword = chain.by(.contains, .{ p.title, p.user().name }),
        .ids = chain.by(.in, p.id),
    }).orderBy(.{p.id}).select(struct { title: []const u8 }, .{}).toList(env.db, env.arena());
    const out = try env.arena().alloc([]const u8, rows.len);
    for (out, rows) |*o, r| o.* = r.title;
    return out;
}

fn expectTitles(want: []const []const u8, got: []const []const u8) !void {
    try expectEqual(want.len, got.len);
    for (want, got) |w, g| try expectEqualStrings(w, g);
}

// filter-by.test.ts:18 按输入对象筛选：没填的跳过、同名列直接写比较方式、多列任一满足、经过导航
test "按表单筛选：没填的跳过、同名列直接写比较方式、几列任一满足、经过导航" {
    var env = try fixture.seeded();
    defer env.deinit();
    try expectTitles(&.{ "orm tips", "sql 100%", "orm_v2", "hello" }, try titles(&env, .{}));
    try expectTitles(&.{"orm tips"}, try titles(&env, .{ .title = "orm", .min_amount = "5" }));
    try expectTitles(&.{ "orm_v2", "hello" }, try titles(&env, .{ .author = "bob", .title = "  " }));
    try expectTitles(&.{ "orm tips", "sql 100%" }, try titles(&env, .{ .keyword = "ali" }));
    try expectTitles(&.{ "orm tips", "sql 100%", "orm_v2", "hello" }, try titles(&env, .{ .ids = &.{} }));
    try expectTitles(&.{ "sql 100%", "orm_v2" }, try titles(&env, .{ .ids = &.{ 2, 3 } }));
}

// filter-by.test.ts:49 区间：任一端为空不限
test "按表单筛选：区间的任一端为空不限" {
    var env = try fixture.seeded();
    defer env.deinit();
    const u = refs.user;
    const form = struct { age: struct { ?i32, ?i32 } }{ .age = .{ 18, null } };
    const rows = try chain.from(fixture.User).filterBy(form, .{ .age = chain.by(.between, u.age) }).select(struct { name: []const u8 }, .{}).toList(env.db, env.arena());
    try expectEqual(1, rows.len);
    try expectEqualStrings("alice", rows[0].name);
}

const SearchRow = struct { id: i64, title: []const u8, amount: fixture.Amount, author: []const u8 };

fn search(env: *fixture.Env, query: []const u8) ![]const i64 {
    const arena = env.arena();
    var diag: chain.Diag = .{};
    const p = refs.post;
    const r = try chain.parseSearchRequest(arena, try std.mem.concat(arena, u8, &.{ "sort=id:asc&", query }), .{ .fields = &.{ "id", "title", "amount", "author" } }, &diag);
    const page = try chain.from(fixture.Post).select(SearchRow, .{ .author = p.user().name }).table(env.db, arena, r, .{ .filterable = .all, .sortable = .all }, &diag);
    const out = try arena.alloc(i64, page.rows.len);
    for (out, page.rows) |*o, row| o.* = row.id;
    return out;
}

// search.test.ts:20 比较方式：eq ne gt ge lt le、lk nl、lml nlml、lmr nlmr、in ni
test "search 参数：比较方式 eq ne gt ge lt le、lk nl、lml nlml、lmr nlmr、in ni" {
    var env = try fixture.seeded();
    defer env.deinit();
    const cases = [_]struct { []const u8, []const i64 }{
        .{ "author=bob", &.{ 3, 4 } },
        .{ "author=bob&author-op=ne", &.{ 1, 2 } },
        .{ "amount=3.00&amount-op=gt", &.{ 1, 2 } },
        .{ "amount=3.00&amount-op=ge", &.{ 1, 2, 4 } },
        .{ "amount=3.00&amount-op=lt", &.{3} },
        .{ "amount=3.00&amount-op=le", &.{ 3, 4 } },
        .{ "title=orm&title-op=lk", &.{ 1, 3 } },
        .{ "title=orm&title-op=nl", &.{ 2, 4 } },
        .{ "title=orm&title-op=lml", &.{ 1, 3 } },
        .{ "title=orm&title-op=nlml", &.{ 2, 4 } },
        .{ "title=tips&title-op=lmr", &.{1} },
        .{ "title=tips&title-op=nlmr", &.{ 2, 3, 4 } },
        .{ "id=1&id=3&id-op=in", &.{ 1, 3 } },
        .{ "id=1&id-1=3&id-op=ni", &.{ 2, 4 } },
    };
    for (cases) |c| std.testing.expectEqualSlices(i64, c[1], try search(&env, c[0])) catch |err| {
        std.debug.print("case {s}\n", .{c[0]});
        return err;
    };
}

// search.test.ts:37 区间：rc ro roc rco 与 nrc …；两端用 -1 / -2，缺一端不限
test "search 参数：区间 rc ro roc rco 和取反的，两端是 -1 / -2，缺一端不限" {
    var env = try fixture.seeded();
    defer env.deinit();
    const cases = [_]struct { []const u8, []const i64 }{
        .{ "amount-1=3.00&amount-2=2000.00&amount-op=rc", &.{ 1, 2, 4 } },
        .{ "amount-1=3.00&amount-2=2000.00&amount-op=ro", &.{1} },
        .{ "amount-1=3.00&amount-2=2000.00&amount-op=roc", &.{ 1, 2 } },
        .{ "amount-1=3.00&amount-2=2000.00&amount-op=rco", &.{ 1, 4 } },
        .{ "amount-1=3.00&amount-2=2000.00&amount-op=nrc", &.{3} },
        .{ "amount-1=10.00&amount-op=rc", &.{ 1, 2 } },
    };
    for (cases) |c| std.testing.expectEqualSlices(i64, c[1], try search(&env, c[0])) catch |err| {
        std.debug.print("case {s}\n", .{c[0]});
        return err;
    };
}

// search.test.ts:48 inn、排序、分页、默认排序；严格模式拒绝不认识的字段与比较方式
test "search 参数：inn、排序、分页、默认排序；严格模式拒绝不认识的字段和比较方式" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var diag: chain.Diag = .{};
    const users = chain.from(fixture.User).select(struct { name: []const u8, age: ?i32 }, .{});
    const S = struct {
        fn names(e: *fixture.Env, q: anytype, query: []const u8) ![]const []const u8 {
            var d: chain.Diag = .{};
            const r = try chain.parseSearchRequest(e.arena(), query, .{ .default_sort = &.{"name:desc"} }, &d);
            const page = try q.table(e.db, e.arena(), r, .{ .filterable = .all, .sortable = .all }, &d);
            const out = try e.arena().alloc([]const u8, page.rows.len);
            for (out, page.rows) |*o, row| o.* = row.name;
            return out;
        }
    };
    try expectTitles(&.{"bob"}, try S.names(&env, users, "age=false&age-op=inn"));
    try expectTitles(&.{ "carol", "alice" }, try S.names(&env, users, "age=true&age-op=inn"));
    // PG 里 NULL 升序排在最后：carol(17)、alice(30)、bob(NULL)，第 2 页是 alice（原版 SQLite 是 carol）
    try expectTitles(&.{"alice"}, try S.names(&env, users, "sort=age:ascend&current=2&pageSize=1"));
    try std.testing.expectError(error.InvalidRequest, chain.parseSearchRequest(arena, "secret=1", .{ .fields = &.{ "id", "title" } }, &diag));
    try std.testing.expectFmt("cannot search by 'secret'", "{f}", .{diag});
    try std.testing.expectError(error.InvalidRequest, chain.parseSearchRequest(arena, "id=1&id-op=zz", .{ .fields = &.{"id"} }, &diag));
    try std.testing.expectFmt("unknown search op 'zz' on 'id'", "{f}", .{diag});
    try expectEqual(null, (try chain.parseSearchRequest(arena, "id=1&id-op=zz", .{ .strict = false }, &diag)).condition);
}

const Rec = struct {
    sql: []const u8 = "",
    params: []const orm.Value = &.{},
    arena: std.mem.Allocator,
    pub fn onExecute(self: *Rec, ev: orm.ExecEvent) void {
        self.sql = self.arena.dupe(u8, ev.sql) catch ev.sql;
        self.params = self.arena.dupe(orm.Value, ev.params) catch ev.params;
    }
};

const Deep = struct {
    pub const reverse_page_after = 5;
};

// performance.test.ts:9 深分页：偏移量过了门槛且超过一半时倒序取再翻回来，结果与正序一致
test "深分页：偏移量过了门槛且过了一半时倒序取再翻回来，结果和正序一样" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    const rows = try arena.alloc(struct { name: []const u8 }, 22);
    for (rows, 1..) |*r, i| r.* = .{ .name = try arena.print("c{d:0>2}", .{i}) };
    _ = try chain.insert(fixture.Company).values(@as([]const @TypeOf(rows[0]), rows)).execute(env.db, arena);
    var rec: Rec = .{ .arena = arena };
    const db = orm.observe(env.db, std.testing.io, &rec).with(Deep{});
    const c = refs.company;
    const q = chain.from(fixture.Company).orderBy(.{c.id}).select(struct { name: []const u8 }, .{});
    const page4 = try q.toPage(db, arena, 4, 5);
    try expectTitles(&.{ "c16", "c17", "c18", "c19", "c20" }, &.{ page4.rows[0].name, page4.rows[1].name, page4.rows[2].name, page4.rows[3].name, page4.rows[4].name });
    try expect(std.mem.find(u8, rec.sql, "ORDER BY t0.id DESC") != null);
    try std.testing.expectEqualDeep(@as([]const orm.Value, &.{ .{ .int = 5 }, .{ .int = 2 } }), rec.params[rec.params.len - 2 ..]);
    // 最后一页不满
    const page5 = try q.toPage(db, arena, 5, 5);
    try expectEqual(2, page5.rows.len);
    try expectEqualStrings("c21", page5.rows[0].name);
    try expectEqualStrings("c22", page5.rows[1].name);
    // 前半段照常正序
    const page2 = try q.toPage(db, arena, 2, 5);
    try expectEqualStrings("c06", page2.rows[0].name);
    try expect(std.mem.find(u8, rec.sql, "ORDER BY t0.id ASC") != null or std.mem.find(u8, rec.sql, "DESC") == null);
    try expectEqual(0, (try q.toPage(db, arena, 9, 5)).rows.len);
}

// performance.test.ts:39 派生表条件穿透：外层的条件换成子查询里的表达式推进去；子查询有窗口函数时一条都不推
test "派生表条件穿透：外层的条件换成子查询里的表达式推进去；子查询有窗口函数时一条都不推" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const u = refs.user;
    const t = refs.upper_user;
    const plain = chain.from(fixture.User).select(fixture.UpperUser, .{ .upper = u.name.upper() }).asTable();
    const query = plain.where(.{ t.upper.startsWith("A"), t.age.gt(18) });
    // 条件进了子查询，外层没有 WHERE
    try fixture.expectSql(query, .{}, "SELECT t0.id, t0.upper, t0.age FROM (SELECT t0.id AS id, UPPER(t0.name) AS upper, t0.age AS age FROM t_user t0 WHERE UPPER(t0.name) LIKE $1 AND t0.age > $2) t0", &.{ .{ .text = "A%" }, .{ .int = 18 } });
    const rows = try query.toList(db, arena);
    try expectEqual(1, rows.len);
    try expectEqualStrings("ALICE", rows[0].upper);

    const r = refs.ranked_user;
    const ranked = chain.from(fixture.User).select(fixture.RankedUser, .{ .rn = chain.rowNumber().over(.{}, .{u.id}) }).asTable().where(.{ r.id.gt(1), r.rn.le(2) });
    // 先过滤会改变编号：条件都留在外层，结果是第 2 个
    try fixture.expectSql(ranked, .{}, "SELECT t0.id, t0.rn FROM (SELECT t0.id AS id, ROW_NUMBER() OVER (ORDER BY t0.id) AS rn FROM t_user t0) t0 WHERE t0.id > $1 AND t0.rn <= $2", &.{ .{ .int = 1 }, .{ .int = 2 } });
    const ranks = try ranked.toList(db, arena);
    try expectEqual(1, ranks.len);
    try expectEqual(2, ranks[0].rn);
}
