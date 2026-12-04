//! 移植自 easy-query-ts `packages/test/test/sqlite.tenant.test.ts`（提交 817d60b）：租户条件的 SQL 文字。
//! 按租户换 schema（inSchema）在 P8。
//! 和原版的不同：当前租户来自执行器的上下文（`db.with(.{ .tenant_id = 7 })`，用户定），不是拦截器里的函数；
//! 这边按 PG 渲染，参数是 $n（租户每出现一次一个参数，和原版一样）；结果列的别名不加引号（PG 在 AS 后面允许保留字）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const Order = fixture.TenantOrder;
const Customer = fixture.TenantCustomer;
const c = refs.tenant_customer;
const t7 = .{ .tenant_id = @as(i32, 7) };

// sqlite.tenant.test.ts:33 filters the root, joins and subqueries with the current tenant
test "租户条件加在根表、JOIN 和子查询上" {
    const co = c.orders().it;
    try fixture.expectSql(chain.from(Customer).where(.{c.orders().any(.{co.customer().name.eq("x")})}).select(struct { id: i32 }, .{}), t7,
        "SELECT t0.id AS id FROM t_customer t0 WHERE EXISTS (SELECT 1 FROM t_order t1 LEFT JOIN t_customer t2 ON t2.id = t1.customer_id AND t2.tenant_id = $1" ++
        " WHERE t1.customer_id = t0.id AND t1.tenant_id = $2 AND t2.name = $3) AND t0.tenant_id = $4", &.{ .{ .int = 7 }, .{ .int = 7 }, .{ .text = "x" }, .{ .int = 7 } });
}

// sqlite.tenant.test.ts:48 puts the tenant condition of an explicitly joined table into its ON clause
test "显式 join 的表的租户条件放进 ON，根表的仍在 WHERE" {
    const o = refs.tenant_order.as("o");
    try fixture.expectSql(chain.from(Customer).leftJoin(o, .{o.customer_id.eq(c.id)}).select(struct { name: []const u8, order: ?i64 }, .{ .name = c.name, .order = o.id }), t7,
        "SELECT t0.name AS name, t1.id AS order FROM t_customer t0 LEFT JOIN t_order t1 ON t1.customer_id = t0.id AND t1.tenant_id = $1 WHERE t0.tenant_id = $2", &.{ .{ .int = 7 }, .{ .int = 7 } });
}

// sqlite.tenant.test.ts:63 moves the tenant conditions of earlier tables into the ON of a right join
test "right join 之前的表的租户条件移进它的 ON；cross join 的在 WHERE" {
    // 主表的租户条件若留在 WHERE，只有右表的行（主表一侧为 NULL）就被过滤掉了
    const o = refs.tenant_order;
    const cu = refs.tenant_customer.as("c");
    try fixture.expectSql(chain.from(Order).rightJoin(cu, .{cu.id.eq(o.customer_id)}).select(struct { order: ?i64, name: []const u8 }, .{ .order = o.id, .name = cu.name }), t7,
        "SELECT t0.id AS order, t1.name AS name FROM t_order t0 RIGHT JOIN t_customer t1 ON t1.id = t0.customer_id AND t1.tenant_id = $1 AND t0.tenant_id = $2", &.{ .{ .int = 7 }, .{ .int = 7 } });
    try fixture.expectSql(chain.from(Order).crossJoin(cu).select(struct { order: i64, name: []const u8 }, .{ .order = o.id, .name = cu.name }), t7,
        "SELECT t0.id AS order, t1.name AS name FROM t_order t0 CROSS JOIN t_customer t1 WHERE t0.tenant_id = $1 AND t1.tenant_id = $2", &.{ .{ .int = 7 }, .{ .int = 7 } });
}

// sqlite.tenant.test.ts:106 evaluates the tenant per statement and fills it on insert
test "租户每条语句从上下文取，insert 时填上" {
    const t8 = .{ .tenant_id = @as(i32, 8) };
    try fixture.expectSql(chain.insert(Order).values(.{ .customer_id = @as(i32, 1) }), t8,
        "INSERT INTO t_order (customer_id, tenant_id) VALUES ($1, $2) RETURNING id", &.{ .{ .int = 1 }, .{ .int = 8 } });
    try fixture.expectSql(chain.delete(Order).where(.{refs.tenant_order.id.eq(1)}), t8,
        "DELETE FROM t_order AS t0 WHERE t0.id = $1 AND t0.tenant_id = $2", &.{ .{ .int = 1 }, .{ .int = 8 } });
}

// sqlite.tenant.test.ts:124 still refuses writes whose only condition is the tenant
test "只剩租户条件的写入仍然拒绝" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var fake: @import("../orm/testing.zig").FakeDb = .{};
    try std.testing.expectError(error.UnconditionalWrite, chain.delete(Order).render(fake.with(t7), arena_state.allocator()));
    _ = orm;
}
