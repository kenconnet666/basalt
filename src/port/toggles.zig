//! 移植自 easy-query-ts `packages/test/test/interceptor-toggles.test.ts`（提交 817d60b）：拦截器的开关。
//! 和原版的不同：拦截器是实体上的规则（租户、软删除、data_scope），按名字关是 `.without(.枚举)`、全关是 `.withoutAll()`、
//! 打开是 `.use(.枚举)`；「只给改、删加的条件」是按语句种类给的 data_scope（select 给空的）；默认关着的是
//! `.opt_in = true` 的 data_scope；只在一个导航上关是导航的 `.without`，只在一张 join 的表上关是 `.joinWithout`。
//! 名字写错是编译错误（compile_errors.zig 的 `without(.tenatn)`）。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const Customer = fixture.GuardCustomer;
const g = refs.guard_customer;
const t7 = .{ .tenant_id = @as(i32, 7) };

const Fake = @import("../orm/testing.zig").FakeDb;

/// 按执行器渲染（执行器上的开关要生效），取 WHERE 之后的部分
fn whereOf(q: anytype, db: anytype, arena: std.mem.Allocator) ![]const u8 {
    const st = try q.render(db, arena);
    const at = std.mem.find(u8, st.sql, " WHERE ") orelse return "";
    return st.sql[at + 7 ..];
}

// interceptor-toggles.test.ts:65 全关时受保护的租户仍在；之后的 use 再打开；Db 级与语句级叠加
test "全关时受保护的租户仍在；之后的 use 再打开；执行器和语句上的叠加" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const db = fake.with(t7);
    try std.testing.expectEqualStrings("t0.tenant_id = $1", try whereOf(chain.from(Customer).withoutAll(), db, arena));
    try std.testing.expectEqualStrings("t0.deleted = FALSE AND t0.tenant_id = $1", try whereOf(chain.from(Customer).withoutAll().use(.soft_delete), db, arena));
    const admin = db.without(.tenant);
    try std.testing.expectEqualStrings("t0.deleted = FALSE", try whereOf(chain.from(Customer), admin, arena));
    // 语句上的在后：执行器关了租户，这条语句再打开
    try std.testing.expectEqualStrings("t0.deleted = FALSE AND t0.tenant_id = $1", try whereOf(chain.from(Customer).use(.tenant), admin, arena));
}

// interceptor-toggles.test.ts:88 默认关着的拦截器按需打开
test "默认关着的数据权限按需打开" {
    const Scoped = fixture.ScopedCustomer;
    try fixture.expectSql(chain.from(Scoped), t7,
        "SELECT t0.id, t0.tenant_id, t0.owner_id, t0.deleted FROM t_guard_customer t0 WHERE t0.deleted = FALSE AND t0.tenant_id = $1", &.{.{ .int = 7 }});
    try fixture.expectSql(chain.from(Scoped).use(.data_scope), t7,
        "SELECT t0.id, t0.tenant_id, t0.owner_id, t0.deleted FROM t_guard_customer t0 WHERE t0.deleted = FALSE AND t0.tenant_id = $1 AND t0.owner_id = 42", &.{.{ .int = 7 }});
}

// interceptor-toggles.test.ts:129 只在一个导航、一张 join 的表上关
test "只在一个导航、一张 join 的表上关" {
    const Scoped = fixture.ScopedCustomer;
    const s = refs.scoped_customer;
    try fixture.expectSql(chain.from(Scoped).select(struct { all: i64, live: i64 }, .{
        .all = s.orders().without(.soft_delete).count(),
        .live = s.orders().count(),
    }), t7, "SELECT (SELECT COUNT(*) FROM t_guard_order t1 WHERE t1.customer_id = t0.id AND t1.tenant_id = $1) AS all," ++
        " (SELECT COUNT(*) FROM t_guard_order t2 WHERE t2.customer_id = t0.id AND t2.deleted = FALSE AND t2.tenant_id = $2) AS live" ++
        " FROM t_guard_customer t0 WHERE t0.deleted = FALSE AND t0.tenant_id = $3", &.{ .{ .int = 7 }, .{ .int = 7 }, .{ .int = 7 } });
    const o = refs.guard_order.as("o");
    try fixture.expectSql(chain.from(Scoped).leftJoin(o, .{o.customer_id.eq(s.id)}).joinWithout(.soft_delete).select(struct { id: i32, order: ?i32 }, .{ .id = s.id, .order = o.id }), t7,
        "SELECT t0.id AS id, t1.id AS order FROM t_guard_customer t0 LEFT JOIN t_guard_order t1 ON t1.customer_id = t0.id AND t1.tenant_id = $1" ++
        " WHERE t0.deleted = FALSE AND t0.tenant_id = $2", &.{ .{ .int = 7 }, .{ .int = 7 } });
}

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
