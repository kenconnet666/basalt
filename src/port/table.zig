//! 移植自 easy-query-ts `packages/test/test/table.test.ts`（提交 817d60b）：列表页的请求 → 查询。
//! 时刻列上只写了日期的区间按整天算（UTC）；时区名不支持（orm.DateTime 只有 UTC，自己定的），查询栏的 rangeOf 没做。
//! 和原版的不同：请求从查询串解析（框架解析好的对象是 HTTP 层的 fromQuery 的事），排序参数保留原文、在 table() 里才拆；
//! 报错是 error.InvalidRequest，原因在 Diag 里。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const u = refs.user;
const allow = .{ .filterable = .all, .sortable = .all };
const Person = struct { name: []const u8, age: ?i32, company: ?[]const u8 };

const people_q = chain.from(fixture.User).select(Person, .{ .company = u.company().name });

fn people() @TypeOf(people_q) {
    return people_q;
}

fn expectNames(expected: []const []const u8, rows: anytype) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.name);
}

// table.test.ts:9 读页码、条数、排序、总数、filter.、search.，其余原样留给使用方
test "表格请求：页码、条数、排序、总数、filter.、search.，其余参数原样留给使用方" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: chain.Diag = .{};
    const r = try chain.parseTableRequest(arena_state.allocator(), "page=2&pageSize=20&sort=-amount,name&total=368&filter.status=draft&filter.status=paid&filter.empty=&search.supplier=%20%E5%90%AF%E8%88%AA%20&keyword=%E6%B3%B5", &diag);
    try expectEqual(2, r.page);
    try expectEqual(20, r.page_size);
    try expectEqualStrings("-amount,name", r.sort);
    try expectEqual(368, r.total.?);
    try expectEqual(1, r.filters.len);
    try expectEqualStrings("status", r.filters[0].key);
    try expectEqual(2, r.filters[0].values.len);
    try expectEqualStrings("supplier", r.searches[0].key);
    try expectEqualStrings("启航", r.searches[0].text);
    try expectEqual(null, r.condition);
    try expectEqualStrings("泵", r.param("keyword").?);
}

// table.test.ts:30 框架解析好的 query 对象也认；没写页码、条数时 1、10；也认 `amount desc` 的排序写法
test "表格请求：没写页码、条数时是 1、10；排序也认 amount desc 的写法" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    const r = try chain.parseTableRequest(env.arena(), "sort=age%20desc,%20name&filter.age=30", &diag);
    try expectEqual(1, r.page);
    try expectEqual(10, r.page_size);
    try expectEqualStrings("30", r.filters[0].values[0]);
    try expectNames(&.{"alice"}, (try people().table(env.db, env.arena(), r, allow, &diag)).rows);
}

// table.test.ts:41 页码、条数不对或条数超过上限时报错
test "表格请求：页码、条数不对或条数超过上限时报错" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: chain.Diag = .{};
    try std.testing.expectError(error.InvalidRequest, chain.parseTableRequest(arena_state.allocator(), "page=0", &diag));
    try std.testing.expectError(error.InvalidRequest, chain.parseTableRequest(arena_state.allocator(), "pageSize=5000", &diag));
    try std.testing.expectFmt("pageSize must not exceed 2000, got 5000", "{f}", .{diag});
}

fn request(env: *fixture.Env, query: []const u8, diag: *chain.Diag) !chain.TableRequest {
    return chain.parseTableRequest(env.arena(), query, diag);
}

// table.test.ts:52 表头筛选按列的类型读值（数字列的 30）、关键字筛选是包含、排序按结果列；数出总数
test "table：表头筛选按列的类型读值、关键字是包含、排序按结果列，数出总数" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    const page = try people().table(env.db, env.arena(), try request(&env, "filter.age=30&filter.age=17&search.name=a&sort=-age", &diag), allow, &diag);
    try expectNames(&.{ "alice", "carol" }, page.rows);
    try expectEqual(2, page.total);
    try expectEqual(10, page.size);
}

// table.test.ts:64 筛选、排序可以用导航带出的列（company）；带了 total 时不再数行数
test "table：筛选、排序可以用导航带出的列；带了 total 时不再数行数" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    const page = try people().table(env.db, env.arena(), try request(&env, "filter.company=acme&sort=name&total=99&pageSize=1", &diag), allow, &diag);
    try expectNames(&.{"alice"}, page.rows);
    try expectEqual(99, page.total);
}

// table.test.ts:75 只认结果里的列：不在结果里、或不能搜索的列报错，并列出能用哪些
test "table：只认结果里的列，报错列出能用哪些；数字列不能搜关键字；值读不出来报错" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    try std.testing.expectError(error.InvalidRequest, people().table(env.db, env.arena(), try request(&env, "sort=attrs", &diag), allow, &diag));
    try std.testing.expectFmt("cannot sort by 'attrs' (allowed: name, age, company)", "{f}", .{diag});
    try std.testing.expectError(error.InvalidRequest, people().table(env.db, env.arena(), try request(&env, "search.age=3", &diag), allow, &diag));
    try std.testing.expectError(error.InvalidRequest, people().table(env.db, env.arena(), try request(&env, "filter.age=x", &diag), allow, &diag));
    try std.testing.expectFmt("'age' expects an integer, got 'x'", "{f}", .{diag});
}

// table.test.ts:90 没有 select 时结果列就是实体的列
test "table：没有 select 时结果列就是实体的列" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    const page = try chain.from(fixture.User).table(env.db, env.arena(), try request(&env, "sort=-name&pageSize=1", &diag), allow, &diag);
    try expectEqualStrings("carol", page.rows[0].name);
}

// table.test.ts:97 条件树（FilterBar 的高级筛选）：all / any / not、between、in、contains、empty，字段只认结果列
test "table：条件树（all / any / not、比较、in、contains、空），字段只认结果列" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    var r: chain.TableRequest = .{ .condition = "{\"all\":[{\"any\":[{\"field\":\"age\",\"op\":\"gte\",\"value\":18},{\"field\":\"age\",\"op\":\"empty\"}]}," ++
        "{\"not\":{\"field\":\"name\",\"op\":\"contains\",\"value\":\"ob\"}},{\"field\":\"company\",\"op\":\"in\",\"value\":[\"acme\"]}]}" };
    try expectNames(&.{"alice"}, (try people().table(env.db, env.arena(), r, allow, &diag)).rows);
    r.condition = "{\"field\":\"attrs\",\"op\":\"exists\"}";
    try std.testing.expectError(error.InvalidRequest, people().table(env.db, env.arena(), r, allow, &diag));
    r.condition = "{";
    try std.testing.expectError(error.InvalidRequest, people().table(env.db, env.arena(), r, allow, &diag));
}

// table.test.ts:124 日期时间列上只写了日期的区间按整天算（时区名、rangeOf 不移植）
test "table：时刻列上只写了日期的区间按整天算" {
    var env = try fixture.seeded();
    defer env.deinit();
    var diag: chain.Diag = .{};
    const created = chain.from(fixture.User).select(struct { name: []const u8, created_at: @import("../orm/orm.zig").DateTime }, .{});
    // 种子数据的时刻是 2026-01-02T03:04:05Z
    var r: chain.TableRequest = .{ .condition = "{\"field\":\"created_at\",\"op\":\"between\",\"value\":[\"2026-01-02\",\"2026-01-02\"]}" };
    try expectEqual(3, (try created.table(env.db, env.arena(), r, allow, &diag)).total);
    r.condition = "{\"field\":\"created_at\",\"op\":\"between\",\"value\":[\"\",\"2026-01-01\"]}";
    try expectEqual(0, (try created.table(env.db, env.arena(), r, allow, &diag)).total);
    // 写了时刻的一端照常比
    r.condition = "{\"field\":\"created_at\",\"op\":\"gte\",\"value\":\"2026-01-02T03:04:06Z\"}";
    try expectEqual(0, (try created.table(env.db, env.arena(), r, allow, &diag)).total);
}
