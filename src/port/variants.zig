//! 移植自 easy-query-ts（提交 817d60b）：多态实体（`packages/test/test/union.test.ts`）、计算属性（`test/test/computed.test.ts`）。
//! 和原版的不同：多态实体的表是普通的结构体，按判别列收窄的行是自己写的 `union(enum)`（`orm.variants(.kind, Row)`），
//! 读成联合是 `toVariants`（toList 仍是整行），插入用 `orm.fromVariant`；子类型写错、不存在的子类型是编译错误。
//! 计算属性是实体上 computed 里的函数，生成的引用上是同名的方法（`u.label()`）；原版的 include 这边写成 select。
//! 校验器（union.test.ts:95）不移植（Standard Schema）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const sql = @import("../orm/sql.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Payment = fixture.Payment;

// union.test.ts:56
test "多态实体：建表是判别列和各子类型的列（表里都可空）" {
    try std.testing.expect(std.mem.endsWith(u8, orm.ddl.createTable(Payment, .postgres), "kind text NOT NULL, card_no text, holder text, open_id text)"));
}

// union.test.ts:63
test "多态实体：插入先选子类型；读出的行按判别列收窄；variant 只要一种" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const rows = [_]Payment{
        orm.fromVariant(Payment, .{ .card = .{ .amount = try fixture.Amount.parse("10.00"), .card_no = "4111", .holder = null } }),
        orm.fromVariant(Payment, .{ .wechat = .{ .amount = try fixture.Amount.parse("2.50"), .open_id = "o-1" } }),
    };
    _ = try chain.insert(Payment).values(@as([]const Payment, &rows)).execute(db, arena);
    const all = try chain.from(Payment).orderBy(.{refs.payment.id}).toVariants(db, arena);
    var seen: [2][]const u8 = undefined;
    for (all, &seen) |p, *o| o.* = switch (p) {
        .card => |c| try arena.print("card {s}", .{c.card_no}),
        .wechat => |w| try arena.print("wechat {s}", .{w.open_id}),
    };
    try expectEqualStrings("card 4111", seen[0]);
    try expectEqualStrings("wechat o-1", seen[1]);
    const cards = try chain.from(Payment).variant(.card).toList(db, arena);
    try expectEqual(1, cards.len);
    try expectEqualStrings("4111", cards[0].card_no);
    try expectEqual(1, try chain.from(Payment).variant(.wechat).count(db, arena));
    // 库里的行缺了这种子类型要的列：读出报错（这边新增）
    try env.exec("UPDATE t_payment SET card_no = NULL WHERE kind = 'card'");
    try std.testing.expectError(error.InvalidVariant, chain.from(Payment).variant(.card).toList(db, arena));
}

// brand.check.ts（原版只参与 tsc；这边在库上跑一遍，品牌对不上的写法在 compile_errors.zig）
test "带品牌的主键、外键：库里是整数，结果、条件、导航、find 都带品牌" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const C = fixture.BCustomer;
    const O = fixture.BOrder;
    const cid: fixture.CustomerId = @enumFromInt(try chain.insert(C).values(.{ .name = "ann" }).returnId(db, arena));
    const oid: fixture.OrderId = @enumFromInt(try chain.insert(O).values(.{ .customer_id = cid, .seller_id = @as(i64, 7) }).returnId(db, arena));
    const o = refs.b_order;
    const rows = try chain.from(O).select(struct { id: fixture.OrderId, customer: fixture.CustomerId }, .{ .customer = o.customer_id }).toList(db, arena);
    try expectEqual(oid, rows[0].id);
    try expectEqual(cid, rows[0].customer);
    try expectEqual(1, try chain.from(O).where(.{o.customer_id.eq(cid)}).count(db, arena));
    try expectEqual(1, try chain.from(O).where(.{o.customer().id.eq(cid)}).count(db, arena));
    try expectEqual(cid, (try chain.from(O).find(db, arena, oid)).?.customer_id);
    try std.testing.expect(std.mem.find(u8, orm.ddl.createTable(O, .postgres), "customer_id bigint NOT NULL") != null);
}

// computed.test.ts:22
test "计算属性：where、orderBy、select、table() 里都能用，类型来自表达式" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const u = refs.user;
    const rows = try chain.from(fixture.User).where(.{u.post_count().ge(1)}).orderBy(.{u.label()}).select(struct { label: []const u8, stage: []const u8, posts: i64, company: ?[]const u8 }, .{
        .label = u.label(),
        .stage = u.stage(),
        .posts = u.post_count(),
        .company = u.company_name(),
    }).toList(db, arena);
    try expectEqual(2, rows.len);
    try expectEqualStrings("alice#1", rows[0].label);
    try expectEqualStrings("成年", rows[0].stage);
    try expectEqual(2, rows[0].posts);
    try expectEqualStrings("acme", rows[0].company.?);
    try expectEqualStrings("bob#2", rows[1].label);
    try expectEqualStrings("未知", rows[1].stage);

    const carol = try chain.from(fixture.User).where(.{u.name.eq("carol")}).select(struct { name: []const u8, stage: []const u8 }, .{ .stage = u.stage() }).single(db, arena);
    try expectEqualStrings("未成年", carol.stage);
    try expectEqualStrings("carol", carol.name);

    var diag: chain.Diag = .{};
    const r = try chain.parseTableRequest(arena, "filter.stage=%E6%88%90%E5%B9%B4", &diag);
    const page = try chain.from(fixture.User).select(struct { name: []const u8, stage: []const u8 }, .{ .stage = u.stage() }).table(db, arena, r, .{ .filterable = .all }, &diag);
    try expectEqual(1, page.rows.len);
    try expectEqualStrings("alice", page.rows[0].name);
}
