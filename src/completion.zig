//! 补全探针：`zig build test-completion` 用真的 ZLS 在每个 `// complete` 行请求补全（规则见 tools/check.zig）。
//! 公开的写法都要在这里有一条：加了新写法就加探针，补全不出来的写法不收。这个文件不编译（探针行是半句）。

const std = @import("std");
const chain = @import("orm/chain.zig");
const orm = @import("orm/orm.zig");
const testing = @import("orm/testing.zig");
const refs = @import("orm/refs.zig");
const schema = @import("orm/schema.zig");
const http = @import("basalt.zig").http;

const PostCard = struct { title: []const u8, author: []const u8 };
const UserCard = struct { id: i64, company: ?[]const u8, posts: []const PostCard };

/// 列类型（orm/types.zig）：时刻、定点小数、JSON 列；用移植测试的 fixture（它的列类型最全）
fn typeProbes(row: port.User, post: port.Post) void {
    _ = orm.DateTime. // complete: parse, fromUnixMillis
    _ = row.created_at. // complete: us, unixMillis, format
    _ = row.attrs. // complete-exact: tags
    _ = post.amount. // complete: units, toFloat, eql, format
    _ = port_refs.post.amount. // complete: sum, avg, gt, between
    _ = port_refs.user.created_at. // complete-exact: s, eq, ne, lt, le, gt, ge, in, notIn, inCsv, isNull, isNotNull, between, asc, desc, count, max, min, year, month, day, hour, minute, second, dayOfYear, dayOfWeek, isoDayOfWeek, addYears, addMonths, addDays, addHours, addMinutes, add, diffDays, diff, format, dateTrunc, orElse, eqNullSafe, nth
    _ = port_refs.user.created_at.addDays(1). // complete: year, dateTrunc, gt, between
    _ = port_refs.user.created_at.year(). // complete: eq, gt, plus, sum
    _ = port_refs.post.amount.round(1). // complete: eq, gt, plus, abs
    _ = port_refs.post.title.joining(","). // complete: orderBy, asc, desc
    _ = chain.pg.jsonb(port_refs.fn_item.attrs). // complete-exact: x, hasKey, hasAnyKey, hasAllKeys, contains, pathExists, pathMatch
}

/// P5 加的列类型：数组、JSON、uuid、不带时区的日期时间、一天里的时间、加密、pg 的数组 / 全文检索
fn columnTypeProbes(a: port.Article, e: port.Ext) void {
    _ = port_refs.article.tags. // complete-exact: s, has, hasAll, hasAny, arrayLength, eq, isNull, isNotNull
    _ = port_refs.article.tags.arrayLength(). // complete: eq, gt, plus, sum
    _ = a.tags. // complete: items, eql, toSql
    _ = orm.Array(i32). // complete: of, fromSql
    _ = port_refs.pref.settings. // complete-exact: s, json, jsonText, jsonNumber, jsonBoolean, jsonLength, jsonHas, jsonSet, jsonAppend, jsonRemove, jsonMerge, jsonSome, eq, isNull, isNotNull
    _ = port_refs.pref.settings.jsonSet(.{.theme}, "x"). // complete: jsonSet, jsonAppend, jsonRemove, jsonMerge
    _ = port_refs.topic.extra.jsonText(.{.code}). // complete: eq, like, contains, upper
    _ = port_refs.topic.extra.jsonNumber(.{ .profile, .age }). // complete: eq, lt, plus, sum
    _ = chain.elemText(.sku). // complete: eq, like, contains
    _ = chain.elemNum(.qty). // complete: eq, gt, plus
    _ = orm.Uuid. // complete: parse, v7, fromSql
    _ = orm.LocalDateTime. // complete: parse, fromCivil
    _ = orm.Time. // complete: parse, of
    _ = e.raw. // complete: bytes, eql
    _ = port_refs.ext.starts_at. // complete: year, month, addDays, dateTrunc
    _ = orm.crypto. // complete: setKey, encrypt, decrypt, Encrypted, Segments
    _ = port_refs.secret_user.phone. // complete: eq, contains, startsWith, endsWith
    _ = chain.pg. // complete: jsonb, array, fulltext
    _ = chain.pg.array(port_refs.article.tags). // complete-exact: x, hasAll, hasAny, length
    _ = chain.pg.fulltext(port_refs.post.title). // complete-exact: x, matches, rank
}

/// P5：值对象、多态实体、计算属性
fn modelProbes(shop: port.Shop, cards: []const port.PaymentRow) void {
    _ = port_refs.shop.address. // complete-exact: province, city, street, geo
    _ = port_refs.shop.address.geo. // complete-exact: lat, lng
    _ = port_refs.shop.address.city. // complete: eq, like, asc
    _ = shop.address. // complete: province, city, street, geo
    _ = chain.from(port.Payment). // complete: toVariants, variant
    _ = chain.from(port.Payment).variant(.card). // complete-exact: q, toList, first, count
    _ = cards[0].card. // complete: amount, card_no, holder
    _ = orm. // complete: variants, fromVariant, toVariant, VariantRow
    _ = port_refs.user. // complete: label, stage, post_count, company_name
    _ = port_refs.user.label(). // complete: eq, like, asc
    _ = port_refs.user.post_count(). // complete: eq, gt, plus
    _ = port_refs.b_order.customer_id. // complete: eq, in, isNull
}

/// P6：运行时（流式读、只读、超时 / 取消、原生 SQL、钩子、读写分离）
fn runtimeProbes(pdb: *postgres.Db, ptx: *postgres.Tx, it: *chain.Stream(schema.User, &.{}, *postgres.Db)) void {
    _ = chain.native("SELECT 1", .{}). // complete-exact: args, render, rows, toList, execute
    _ = it. // complete: next, deinit
    _ = orm.readOnly(pdb). // complete: query, begin, with
    _ = pdb.withTimeout(100). // complete: withCancel, begin, query, with
    _ = pdb. // complete: beginOpts, notify, listen, withTimeout, withCancel
    _ = ptx. // complete: advisoryLock, notify, withTimeout, withCancel
    _ = orm.executors. // complete: observe, readOnly, replicated, hooks, statementSpans, queryWatch
    _ = chain.from(schema.User). // complete: stream
}

/// P7：建表、同步、迁移、由库生成实体
fn ddlProbes(plan: orm.ddl.Plan, s: orm.ddl.DbSchema) void {
    _ = orm.ddl. // complete: createTable, createStatements, introspect, planSync, syncTables, createTables, dropTables, tableExists, migrate, migration, migrationSource, entitySource
    _ = plan. // complete-exact: statements, differences
    _ = s. // complete: tables, enums, table, enumOf
    _ = s.tables[0]. // complete: name, comment, columns, primary_key, indexes, foreign_keys, column
}

/// P8：按表单筛选、search 参数、换表名
fn extraProbes(pdb: *postgres.Db) void {
    _ = chain.from(schema.User). // complete: filterBy, where, toPage
    _ = chain.from(schema.User).filterBy(.{ .name = @as(?[]const u8, null) }, .{ .name = .contains }). // complete: where, orderBy, toList, toPage
    _ = chain. // complete: by, parseSearchRequest, SearchOpts, FilterOp
    _ = orm.mapTables(pdb, .{.{ schema.User, "t_user_old" }}). // complete: query, exec, begin, with
    _ = orm. // complete: mapTables, inSchema
}

/// 后做的那组：派生表、UNION、CTE（行是实体模块里的派生实体，refgen 给它生成引用）
fn derivedProbes(db: *testing.FakeDb, arena: std.mem.Allocator) !void {
    const pp = port_refs.post;
    const q = chain.from(port.Post).select(port.TopPost, .{ .rn = chain.rowNumber().over(.{pp.user_id}, .{pp.amount.desc()}) });
    _ = q. // complete: asTable, union_, unionAll, with, withRecursive
    _ = q.asTable(). // complete: where, orderBy, select, count, toPage, toList
    _ = port_refs.top_post. // complete-exact: id, user_id, rn, as, of
    _ = port_refs.top_post.rn. // complete: eq, gt, plus, sum
    _ = port_refs.post_stats.as("s"). // complete-exact: user_id, posts, top, as, of
    _ = q.union_(q). // complete: where, orderBy, limit, offset, count, unionAll
    const big = chain.from(port.Post).select(port.Big, .{});
    _ = chain.from(port.Big).with(big). // complete: where, groupBy, select, with, toList
    const rows = try q.asTable().where(.{port_refs.top_post.rn.eq(1)}).toList(db, arena);
    _ = rows[0]. // complete-exact: id, user_id, rn
    const s = port_refs.post_stats.as("s");
    const stats = chain.from(port.Post).groupBy(.{pp.user_id}).select(port.PostStats, .{ .posts = chain.count(), .top = pp.amount.max() });
    _ = chain.from(port.User).leftJoin(s.of(stats), .{s.user_id.eq(port_refs.user.id)}). // complete: where, select, orderBy, toList
}

/// P2 加的写法：函数、CASE、窗口、聚合、查询的形态
fn queryProbes() void {
    const u = refs.user;
    const p = refs.post;
    _ = chain.caseWhen(.{.{ u.age.lt(18), "minor" }}, "adult"). // complete: eq, ne, lt, isNull, asc, desc, sum, count, max
    _ = chain.text("{}", .{u.name}). // complete: eq, like, contains, upper, length, ltrim
    _ = chain.sql(bool, "{} > 0", .{u.age}). // complete: eq, ne, isNull, asc, desc
    _ = chain.greatest(.{ u.age, 20 }). // complete: eq, gt, plus, sum
    _ = chain.now(). // complete: gt, lt, year, addDays
    _ = chain.lag(p.title, 1). // complete-exact: a, over
    _ = chain.firstValue(p.title).over(.{}, .{p.id}). // complete: rows, asc, desc
    _ = chain.count(). // complete: filter, over, eq, gt
    _ = chain.count().filter(.{u.age.gt(1)}). // complete: filter, over, eq, gt
    _ = chain.grouping(p.user_id). // complete: eq, gt
    _ = u.name.substring(0, 3). // complete: eq, upper, length
    _ = u.posts(). // complete: joining
    const q = chain.from(schema.User);
    _ = q. // complete: distinct, distinctOn, rollup, cube, hint, forUpdateNoWait, forUpdateSkipLocked, forShare, forNoKeyUpdate, sum, avg, max, min, countDistinct, single, firstOrThrow, whereKey, whereKeys, explain, toTree
}

/// P3 加的写法：关系的声明和选项、导航上的子查询、分组 join、子查询、join、过滤条件的开关、按键填充
fn relationProbes(db: *testing.FakeDb) void {
    const pu = port_refs.user;
    const pp = pu.posts().it;
    _ = orm. // complete: one, many, manyToMany, manyOn, oneOn, pathMany, pathOne, oneOfMany
    _ = orm.one(port.Company, .company_id, .id). // complete: with
    _ = port_refs.post_self. // complete: id, amount, user
    _ = port_refs.user_owner. // complete: id, name, posts
    _ = pu. // complete: latest_post, peers, big_posts, rich_posts, acme
    _ = pu.latest_post(). // complete: title, amount, user, comments
    _ = port_refs.post.company(). // complete: name, users, posts
    _ = pu.posts(). // complete: without, all, countDistinct, groupJoin
    _ = pu.posts().groupJoin(). // complete-exact: m, count, countWhere, countDistinct, sum, avg, max, min, joining
    _ = pp.title.nth(pu.posts(), 0). // complete: eq, startsWith, upper
    _ = pu.posts().groupJoin().count(). // complete: eq, ge, desc
    const q = chain.from(port.User);
    _ = q. // complete: rightJoin, crossJoin, joinWithout, fillMany, fillOne, withoutAll, use
    _ = q.use(. // complete-exact: soft_delete, tenant, data_scope
    _ = db.with(.{}). // complete: use, without
}

/// P4 加的写法：写入语句的新方法、写列的策略、差异更新、聚合保存、写入事件
fn writeProbes(row: port.User, ev: chain.WriteEvent) void {
    const pu = port_refs.user;
    _ = chain. // complete: save, remove, excluded, Columns, WriteOpts
    _ = chain.update(port.User). // complete: orderBy, limit, expectRows, ignoreVersion, withVersion, changes, returning
    _ = chain.update(port.User).set(.{ .name = "x" }).where(.{pu.id.eq(1)}). // complete: orderBy, limit, expectRows, returning, execute
    _ = chain.delete(port.User). // complete: orderBy, limit, expectRows, withVersion, returning, hardDelete
    _ = chain.insert(port.User). // complete: values, columns, fromQuery, returning
    _ = chain.insert(port.User).values(row). // complete: columns, returning, onConflict, execute
    _ = chain.insert(port.User).values(row).onConflict(.{pu.id}).merge(.{pu.name}). // complete: onlyIf, execute
    _ = chain.update(port.User).entity(row). // complete: columns, execute, render
    _ = chain.update(port.User).entities(&.{row}). // complete: batch, columns, execute
    _ = chain.update(port.User).changes(row, .{ .name = "x" }). // complete: execute, render
    _ = chain.save(port.User, .{ .name = "x" }, .{}). // complete-exact: value, execute
    _ = chain.remove(port.User, @as(i64, 1), .{}). // complete-exact: key, execute
    _ = ev. // complete: set, before, beforeRows
    _ = chain.Columns. // complete-exact: all, not_null, null
}

const port = @import("port/fixture.zig");
const postgres = @import("orm/postgres.zig");
const port_refs = @import("port/refs.zig");

fn probes(db: *testing.FakeDb, arena: std.mem.Allocator, min_age: ?i32) !void {
    const u = refs.user;
    const p = u.posts().it;

    // 引用：列是字段，导航是方法；类型声明 Entity 不出现在补全里（不能经实例访问），as 是显式 join 用的别名
    _ = u. // complete-exact: id, name, age, company_id, created_at, company, posts, roles, as
    _ = u.company(). // complete-exact: id, name, city, users, as
    _ = p. // complete-exact: id, user_id, title, score, user, comments, as
    _ = p.comments().it. // complete-exact: id, post_id, body, post, as
    _ = refs.comment.post().user().company(). // complete: city, users

    // 一对多导航
    _ = u.posts(). // complete: it, where, orderBy, any, none, count, toList, limit, first
    _ = u.posts().orderBy(.{p.score.desc()}).limit(3). // complete: toList, where, orderBy
    _ = u.posts().where(.{p.score.gt(1)}). // complete: it, orderBy, any, none, count, toList
    _ = u.posts().orderBy(.{p.score.desc()}). // complete: toList, any, count

    // 列和表达式上的运算
    // 按列的类型分三类，各有自己的方法（s 是包着的来源，字段藏不掉）
    _ = u.name. // complete-exact: s, eq, ne, lt, le, gt, ge, in, notIn, inCsv, isNull, isNotNull, asc, desc, count, max, min, like, startsWith, endsWith, contains, lower, upper, trim, length, notStartsWith, notEndsWith, startsWithIgnoreCase, endsWithIgnoreCase, containsIgnoreCase, matches, matchesIgnoreCase, eqNullSafe, substring, substringFrom, replace, indexOf, left, right, padStart, padEnd, ltrim, rtrim, compare, concat, collate, orElse, nullIf, countDistinct, joining, nth
    _ = u.age. // complete-exact: s, eq, ne, lt, le, gt, ge, in, notIn, inCsv, isNull, isNotNull, asc, desc, count, max, min, between, plus, minus, times, div, abs, sum, avg, countDistinct, eqNullSafe, round, truncate, floor, ceil, sign, mod, power, sqrt, ln, log10, log, atan2, castText, castFloat, castDecimal, orElse, nullIf, nth
    _ = u.age.plus(1). // complete: eq, ne, gt, ge, lt, le, between, plus, minus, times, abs, asc, desc
    _ = u.name.lower(). // complete: eq, like, contains, upper, length
    _ = u.name.length(). // complete: plus, between, sum
    _ = refs.user_role.user_id. // complete: eq, between
    _ = chain.rowNumber(). // complete-exact: over
    _ = p.score.sum().over(.{p.user_id}, .{}). // complete: asc, desc
    _ = u.posts().count(). // complete: eq, gt, ge, lt, asc, desc

    // 入口和构建器
    _ = chain. // complete: from, insert, update, delete, or_, not_, descendantsOf, ancestorsOf, ctxValue, WriteEvent
    _ = refs.doc_self. // complete: id, owner_id, title, public
    _ = chain.from(schema.Doc).without(. // complete: data_scope, tenant, soft_delete
    const ev: chain.WriteEvent = undefined;
    _ = ev. // complete: kind, table, entity, sql, params, affected, key, arena
    _ = chain.from(schema.User). // complete: where, orderBy, select, limit, toList, render
    const q = chain.from(schema.User).where(.{if (min_age) |a| u.age.ge(a) else null}).orderBy(.{u.id});
    _ = q. // complete: where, orderBy, select, limit, toList, render
    _ = chain.insert(schema.User). // complete: values, without
    _ = chain.insert(schema.User).values(.{ .name = "a" }). // complete: render, onConflict, execute, returnId, returnIds, returnEntity
    _ = chain.insert(schema.User).values(.{ .name = "a" }).onConflict(.{u.id}). // complete: ignore, merge
    _ = chain.insert(schema.User).values(.{ .name = "a" }).onConflict(.{u.id}).ignore(). // complete: render, execute
    _ = chain.update(schema.User). // complete: set, where, all, without, render, execute, entity, entities
    _ = chain.delete(schema.User). // complete: where, all, hardDelete, without, render, execute, entity
    _ = chain.delete(schema.User).all(). // complete: render, execute, hardDelete

    // 拦截器：实体上的规则、执行器的上下文、按名字关掉（参数是枚举，枚举字面量能补全）
    _ = orm. // complete: now, ctx, Scoped, Filter
    _ = chain.from(schema.Folder).without(. // complete-exact: soft_delete, tenant, data_scope
    _ = db.without(. // complete-exact: soft_delete, tenant, data_scope
    const scoped = db.with(.{ .tenant_id = @as(i64, 7) });
    _ = scoped. // complete: query, exec, begin, without
    _ = refs.note. // complete: tenant_id, version, created_by, updated_at, deleted_at, folder
    const user: schema.User = .{ .id = 1, .name = "a", .age = null, .company_id = null, .created_at = 0 };
    _ = chain.update(schema.User).entity(user). // complete: execute, render
    _ = chain.update(schema.User).entities(&.{user}). // complete: execute
    const made = try chain.insert(schema.User).values(.{ .name = "a", .created_at = @as(i64, 0) }).returnEntity(db, arena);
    _ = made. // complete-exact: id, name, age, company_id, created_at

    // 结果：select 给的类型，顺着 where / orderBy / select / toList 推下来，不写类型标注
    const rows = try q.select(UserCard, .{ .company = u.company().name, .posts = u.posts().toList(.{ .author = p.user().name }) }).toList(db, arena);
    _ = rows[0]. // complete-exact: id, company, posts
    _ = rows[0].posts[0]. // complete-exact: title, author
    const inline_rows = try chain.from(schema.User).select(struct { id: i64, n: u32 }, .{ .n = u.posts().count() }).toList(db, arena);
    _ = inline_rows[0]. // complete-exact: id, n
    const entities = try chain.from(schema.User).limit(10).toList(db, arena);
    _ = entities[0]. // complete-exact: id, name, age, company_id, created_at

    // 聚合与分组
    _ = p.score. // complete: sum, avg, max, min, count, eq, gt
    _ = p.score.max(). // complete: eq, gt, ge, lt, le, asc, desc
    _ = chain.count(). // complete: eq, gt, ge, lt, le, asc, desc
    _ = u.posts(). // complete: sum, avg, max, min, count
    _ = u.posts().max(p.score). // complete: eq, gt, ge, lt, le, asc, desc
    _ = chain.from(schema.Post).groupBy(.{p.user_id}). // complete: having, select, orderBy, toList

    // 终结方法和它们的结果
    _ = q. // complete: groupBy, having, offset, without, forUpdate, sortBy, table, perGroup, first, count, exists, toPage, find
    _ = chain.descendantsOf(schema.Dept, 1, .{}). // complete: where, select, orderBy, toList, count, toPage
    _ = chain.ancestorsOf(schema.Dept, 1, .{ .max_depth = 3 }). // complete: where, select, toList
    _ = chain.from(schema.Post).perGroup(.{p.user_id}, .{p.score.desc()}, 3). // complete: where, select, orderBy, limit, toList, toPage
    var diag: chain.Diag = .{};
    const sorted = try q.sortBy("-age", .all, &diag);
    _ = sorted. // complete: where, select, limit, toList, first, toPage
    _ = (try q.sortBy("name", .{ .name = u.name }, &diag)). // complete: toList, toPage
    const request = try chain.parseTableRequest(arena, "page=2&filter.age=30", &diag);
    _ = request. // complete: page, page_size, sort, total, filters, searches, condition, params, param
    const tpage = try q.table(db, arena, request, .{ .filterable = .all, .sortable = .all }, &diag);
    _ = tpage. // complete-exact: rows, total, page, size
    _ = tpage.rows[0]. // complete-exact: id, name, age, company_id, created_at
    const found = try chain.from(schema.User).find(db, arena, 1);
    _ = found.?. // complete-exact: id, name, age, company_id, created_at
    const page = try q.select(UserCard, .{ .company = u.company().name, .posts = u.posts().toList(.{ .author = p.user().name }) }).toPage(db, arena, 1, 20);
    _ = page. // complete-exact: rows, total, page, size
    _ = page.rows[0]. // complete-exact: id, company, posts
    const one = try chain.from(schema.User).where(.{u.id.eq(1)}).first(db, arena);
    _ = one.?. // complete-exact: id, name, age, company_id, created_at

    // 嵌套对象
    const nested = try chain.from(schema.User).select(struct { id: i64, company: ?struct { name: []const u8 } }, .{}).toList(db, arena);
    _ = nested[0].company.?. // complete-exact: name

    // 软删除的实体
    _ = refs.article. // complete-exact: id, title, author_id, deleted_at, author, replies, as

    // 显式 join：带别名的引用和根上的一样补全
    const j = refs.post.as("j");
    _ = j. // complete-exact: id, user_id, title, score, user, comments, as
    _ = j.user(). // complete: id, name, company, posts
    _ = chain.from(schema.User). // complete: innerJoin, leftJoin
    _ = chain.from(schema.User).innerJoin(j, .{j.user_id.eq(u.id)}). // complete: where, select, leftJoin, toList

    // 多对多：和一对多一样
    _ = u.roles(). // complete: it, where, orderBy, any, none, count, toList
    _ = u.roles().it. // complete-exact: id, name, users, as
    _ = chain.from(schema.Article).without(.soft_delete). // complete: where, select, toList

    // HTTP：处理函数的参数（提取器）、请求、响应
    _ = http. // complete: serve, Router, Path, Query, Json, Request, Response, Created, NoContent, problem
    var req: http.Request = .init(arena, .GET, "/notes?page=1", "");
    _ = req. // complete: arena, method, path, query, headers, body, diag, header
    const res: http.Response = .{};
    _ = res. // complete-exact: status, content_type, body, headers
    const created: http.Created(schema.User) = .{ .value = user };
    _ = created. // complete: value, location
    const body: http.Json(schema.User) = undefined;
    _ = body.value. // complete-exact: id, name, age, company_id, created_at
}
