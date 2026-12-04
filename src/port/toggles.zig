//! 移植自 easy-query-ts `packages/test/test/interceptor-toggles.test.ts`（提交 817d60b）：拦截器的开关。
//! 全关但租户受保护、默认关着按需打开、只在一个导航 / join 上关在 P3。
//! 和原版的不同：拦截器是实体上的规则（租户、软删除、data_scope），按名字关是 `.without(.枚举)`；
//! 「只给改、删加的条件」是按语句种类给的 data_scope（select 给空的）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const Customer = fixture.GuardCustomer;
const g = refs.guard_customer;
const t7 = .{ .tenant_id = @as(i32, 7) };

// interceptor-toggles.test.ts:96 filter 拿到语句种类：只给改、删加的条件不进查询
test "按语句种类的条件：只给改、删加的不进查询；写入语句上也能关" {
    try fixture.expectSql(chain.from(Customer), t7,
        "SELECT t0.id, t0.tenant_id, t0.owner_id, t0.deleted FROM t_guard_customer t0 WHERE t0.deleted = FALSE AND t0.tenant_id = $1", &.{.{ .int = 7 }});
    try fixture.expectSql(chain.update(Customer).set(.{ .owner_id = @as(i32, 1) }).where(.{g.id.eq(1)}), t7,
        "UPDATE t_guard_customer AS t0 SET owner_id = $1 WHERE t0.id = $2 AND t0.deleted = FALSE AND t0.tenant_id = $3 AND t0.owner_id > 0", &.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 7 } });
    try fixture.expectSql(chain.delete(Customer).where(.{g.id.eq(1)}), t7,
        "UPDATE t_guard_customer AS t0 SET deleted = TRUE WHERE t0.id = $1 AND t0.deleted = FALSE AND t0.tenant_id = $2 AND t0.owner_id > 0", &.{ .{ .int = 1 }, .{ .int = 7 } });
    try fixture.expectSql(chain.update(Customer).without(.data_scope).set(.{ .owner_id = @as(i32, 1) }).where(.{g.id.eq(1)}), t7,
        "UPDATE t_guard_customer AS t0 SET owner_id = $1 WHERE t0.id = $2 AND t0.deleted = FALSE AND t0.tenant_id = $3", &.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 7 } });
    try fixture.expectSql(chain.insert(Customer).without(.tenant).values(.{ .id = @as(i32, 1), .tenant_id = @as(i32, 9), .owner_id = @as(i32, 1) }), t7,
        "INSERT INTO t_guard_customer (id, tenant_id, owner_id, deleted) VALUES ($1, $2, $3, FALSE) RETURNING id", &.{ .{ .int = 1 }, .{ .int = 9 }, .{ .int = 1 } });
}
