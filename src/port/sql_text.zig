//! 移植自 easy-query-ts 只断言 SQL 文字的用例（提交 817d60b）：`packages/test/test/sqlite.sql.test.ts`、
//! `relations.test.ts` 的多对多、`packages/pg/test/sql.test.ts` 的参数编号。
//! 和原版的不同：这边按 PG 渲染（$n 参数、标识符不加引号、整行的列不取别名）；LIKE 的转义符用 PG 默认的反斜杠，
//! 不写 ESCAPE；和可空的值比较是编译错误（compile_errors.zig）；空的 in 列表是参数里的空数组（`= ANY($1)`），结果和原版的 1 = 0 一样。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const User = fixture.User;
const u = refs.user;
const none = .{};
const user_cols = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.attrs, t0.created_at FROM t_user t0";

// sqlite.sql.test.ts:10 renders conditions, skipping falsy entries
test "条件：是 null 的可选条件不写，包含的文字转义 LIKE 通配符" {
    const age: ?i32 = null;
    try fixture.expectSql(chain.from(User).where(.{
        u.name.contains("a_b"),
        if (age) |a| u.age.ge(a) else null,
        chain.or_(.{ u.age.isNull(), u.age.lt(18) }),
    }).orderBy(.{ u.created_at.desc(), u.id }).limit(10).offset(20), none, user_cols ++
        " WHERE t0.name LIKE $1 AND (t0.age IS NULL OR t0.age < $2) ORDER BY t0.created_at DESC, t0.id LIMIT $3 OFFSET $4", &.{ .{ .text = "%a\\_b%" }, .{ .int = 18 }, .{ .int = 10 }, .{ .int = 20 } });
}

// sqlite.sql.test.ts:32 joins a many-to-one navigation once and renders many-navigations as correlated subqueries
test "多对一导航只 join 一次，一对多是关联子查询" {
    const up = u.posts().it;
    try fixture.expectSql(chain.from(User).where(.{ u.company().name.eq("acme"), u.posts().any(.{up.title.startsWith("orm")}) }).select(struct { id: i64, company: ?[]const u8, posts: i64 }, .{
        .company = u.company().name,
        .posts = u.posts().count(),
    }), none, "SELECT t0.id AS id, t1.name AS company, (SELECT COUNT(*) FROM t_post t2 WHERE t2.user_id = t0.id) AS posts" ++
        " FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id WHERE t1.name = $1 AND EXISTS (SELECT 1 FROM t_post t3 WHERE t3.user_id = t0.id AND t3.title LIKE $2)", &.{ .{ .text = "acme" }, .{ .text = "orm%" } });
}

// sqlite.sql.test.ts:55 renders raw fragments with bound parameters
test "原生 SQL 片段：列写成它的 SQL，值绑定参数" {
    try fixture.expectSql(chain.from(User).where(.{chain.sql(bool, "strpos({}, {}) > 0", .{ u.name, "li" })}).select(struct { id: i64 }, .{}), none,
        "SELECT t0.id AS id FROM t_user t0 WHERE strpos(t0.name, $1) > 0", &.{.{ .text = "li" }});
}

// pg/test/sql.test.ts:67 renders DISTINCT ON with its keys leading the ORDER BY, ILIKE, ~*, COLLATE and the lock strengths
test "PG 的查询写法：DISTINCT ON（键排在 ORDER BY 最前面）、ILIKE、~*、COLLATE、锁的强度、优化器提示" {
    const p = refs.post;
    try fixture.expectSql(chain.from(fixture.Post).distinctOn(.{p.user_id}).orderBy(.{p.id.desc()}).where(.{
        p.title.startsWithIgnoreCase("a"),
        p.title.matchesIgnoreCase("^o"),
    }).select(struct { t: []const u8 }, .{ .t = p.title.collate("C") }), none,
        "SELECT DISTINCT ON (t0.user_id) (t0.title COLLATE \"C\") AS t FROM t_post t0 WHERE t0.title ILIKE $1 AND (t0.title ~* $2) ORDER BY t0.user_id, t0.id DESC", &.{ .{ .text = "a%" }, .{ .text = "^o" } });
    const post_cols = "SELECT t0.id, t0.user_id, t0.title, t0.amount FROM t_post t0";
    try fixture.expectSql(chain.from(fixture.Post).forShare(), none, post_cols ++ " FOR SHARE OF t0", &.{});
    try fixture.expectSql(chain.from(fixture.Post).forNoKeyUpdate(), none, post_cols ++ " FOR NO KEY UPDATE OF t0", &.{});
    try fixture.expectSql(chain.from(fixture.Post).hint("SeqScan(t0)"), none, "SELECT /*+ SeqScan(t0) */ t0.id, t0.user_id, t0.title, t0.amount FROM t_post t0", &.{});
}

// sqlite.sql.test.ts:65 treats empty in-lists as constant conditions
test "空的 in 列表：一行都不匹配，not in 全都匹配" {
    var env = try fixture.seeded();
    defer env.deinit();
    const empty: []const i64 = &.{};
    try std.testing.expectEqual(0, try chain.from(User).where(.{u.id.in(empty)}).count(env.db, env.arena()));
    try std.testing.expectEqual(3, try chain.from(User).where(.{u.id.notIn(empty)}).count(env.db, env.arena()));
}

// sqlite.sql.test.ts:112 renders updates with expressions
test "用表达式更新的 SQL" {
    try fixture.expectSql(chain.update(User).set(.{ .age = u.age.plus(1), .name = "x" }).where(.{u.name.eq("alice")}), none,
        "UPDATE t_user AS t0 SET age = (t0.age + $1), name = $2 WHERE t0.name = $3", &.{ .{ .int = 1 }, .{ .text = "x" }, .{ .text = "alice" } });
}

// sqlite.sql.test.ts:124 refuses unconditional writes unless all() is called
test "条件全被跳过的写入拒绝，写了 all() 才行" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id: ?i64 = null;
    try std.testing.expectError(error.UnconditionalWrite, chain.delete(fixture.Post).where(.{if (id) |v| refs.post.id.eq(v) else null}).render(.postgres, arena));
    try std.testing.expectError(error.UnconditionalWrite, chain.update(fixture.Post).set(.{ .title = "x" }).render(.postgres, arena));
    try fixture.expectSql(chain.update(fixture.Post).set(.{ .title = "x" }).all(), none, "UPDATE t_post AS t0 SET title = $1 WHERE TRUE", &.{.{ .text = "x" }});
}

// sqlite.sql.test.ts:93 inserts rows grouped by the columns they set
test "多行插入按写的列分组（columns(.not_null)）" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    const t = orm.DateTime.fromUnixMillis(0);
    const Row = struct { name: []const u8, age: ?i32, created_at: orm.DateTime, attrs: fixture.Attrs };
    const rows = [_]Row{ .{ .name = "a", .age = null, .created_at = t, .attrs = .{} }, .{ .name = "b", .age = 1, .created_at = t, .attrs = .{} }, .{ .name = "c", .age = null, .created_at = t, .attrs = .{} } };
    var rec: fixture.Recorder = .{ .db = env.db };
    try std.testing.expectEqual(3, try chain.insert(fixture.User).values(@as([]const Row, &rows)).columns(.not_null).execute(&rec, arena));
    try std.testing.expectEqual(2, rec.statements.items.len);
    try std.testing.expectEqualStrings("INSERT INTO t_user (name, created_at, attrs) VALUES ($1, $2, $3), ($4, $5, $6)", rec.statements.items[0]);
    try std.testing.expectEqualStrings("INSERT INTO t_user (name, age, created_at, attrs) VALUES ($1, $2, $3, $4)", rec.statements.items[1]);
}

// sqlite.sql.test.ts:137 joins navigations in writes through a self-join on the primary key
test "写入里的导航：按主键自连接" {
    try fixture.expectSql(chain.update(fixture.User).set(.{ .name = u.company().name.orElse(u.name) }).where(.{u.company().name.startsWith("ac")}), .{},
        "UPDATE t_user AS t0_w SET name = COALESCE(t1.name, t0.name) FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE t0_w.id = t0.id AND t1.name LIKE $1", &.{.{ .text = "ac%" }});
    try fixture.expectSql(chain.delete(fixture.User).where(.{u.company().name.eq("acme")}), .{},
        "DELETE FROM t_user AS t0_w WHERE EXISTS (SELECT 1 FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE t0_w.id = t0.id AND t1.name = $1)", &.{.{ .text = "acme" }});
}

// pg/test/sql.test.ts:125 rewrites orderBy().limit(n) on a delete into a primary-key IN subquery
test "delete 的 orderBy + limit 写成主键 IN 子查询" {
    const p = refs.post;
    try fixture.expectSql(chain.delete(fixture.Post).where(.{p.user_id.eq(1)}).orderBy(.{p.id}).limit(500), .{},
        "DELETE FROM t_post AS t0 WHERE t0.id IN (SELECT t0.id FROM t_post t0 WHERE t0.user_id = $1 ORDER BY t0.id LIMIT $2)", &.{ .{ .int = 1 }, .{ .int = 500 } });
}

// sqlite.sql.test.ts:159 renders explicit joins in call order with their ON conditions
test "显式 join 按调用顺序写，带各自的 ON" {
    const jp = refs.post.as("p");
    const jc = refs.comment.as("c");
    try fixture.expectSql(chain.from(User).innerJoin(jp, .{jp.user_id.eq(u.id)}).leftJoin(jc, .{jc.post_id.eq(jp.id)}).select(struct { name: []const u8, title: []const u8, body: ?[]const u8 }, .{
        .name = u.name,
        .title = jp.title,
        .body = jc.body,
    }), none, "SELECT t0.name AS name, t1.title AS title, t2.body AS body FROM t_user t0 INNER JOIN t_post t1 ON t1.user_id = t0.id LEFT JOIN t_comment t2 ON t2.post_id = t1.id", &.{});
}

// relations.test.ts:10 renders a many-to-many any() as a subquery that joins the junction table
test "多对多的 any 是 JOIN 中间表的子查询" {
    const ur = u.roles().it;
    try fixture.expectSql(chain.from(User).where(.{u.roles().any(.{ur.name.eq("dev")})}).select(struct { id: i64 }, .{}), none,
        "SELECT t0.id AS id FROM t_user t0 WHERE EXISTS (SELECT 1 FROM t_role t1 INNER JOIN t_user_role t2 ON t2.role_id = t1.id WHERE t2.user_id = t0.id AND t1.name = $1)", &.{.{ .text = "dev" }});
}

// pg/test/sql.test.ts:18 numbers placeholders and keeps booleans
test "PG 的参数按 $n 编号，一组值展开" {
    try fixture.expectSql(chain.from(User).where(.{ u.name.eq("a"), u.age.in(.{ 1, 2 }) }).select(struct { id: i64 }, .{}), none,
        "SELECT t0.id AS id FROM t_user t0 WHERE t0.name = $1 AND t0.age IN ($2, $3)", &.{ .{ .text = "a" }, .{ .int = 1 }, .{ .int = 2 } });
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqual(1, (try chain.from(User).where(.{u.id.eq(1)}).render(.postgres, arena_state.allocator())).params.len);
    _ = orm;
}
