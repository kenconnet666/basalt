//! 移植自 easy-query-ts（提交 817d60b）：JSON 列——按路径取值（suite.ts「json functions」、`test/test/json-functions.test.ts`）、
//! UPDATE 里改一部分和按数组元素过滤（suite.ts「JSON edits」、`pg/test/sql.test.ts`）、列的类型自己校验（`test/test/json-schema.test.ts`）。
//! 和原版的不同：路径是编译期的元组 `.{ .items, 0, .name }`（写错的路径、类型不对的终点是编译错误，见 compile_errors.zig）；
//! jsonSome 的元素字段类型来自列的 Zig 类型，条件里写 `chain.elemText(.sku)` / `elemNum(.qty)`；
//! 校验是 JSON 类型自己的 `validate`（原版是 Standard Schema），报错是它返回的错误。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// pg/test/sql.test.ts:43
test "JSON 的修改和 jsonSome：jsonb_set 的值是 JSONB 参数，数组元素用 jsonb_to_recordset 展开" {
    const o = refs.j_order;
    try fixture.expectSql(
        chain.update(fixture.JOrder).set(.{ .body = o.body.jsonSet(.{ .items, 0, .qty }, 2) }).where(.{o.body.jsonSome(.{.items}, .{ chain.elemText(.sku).eq("A1"), chain.elemNum(.qty).gt(2) })}),
        .{},
        "UPDATE t_jorder AS t0 SET body = jsonb_set(t0.body, '{items,0,qty}', CAST($1 AS jsonb))" ++
            " WHERE EXISTS (SELECT 1 FROM jsonb_to_recordset(t0.body #> '{items}') AS eq_j(sku text, qty bigint) WHERE eq_j.sku = $2 AND eq_j.qty > $3)",
        &.{ .{ .text = "2" }, .{ .text = "A1" }, .{ .int = 2 } },
    );
}

// suite.ts:821
test "一条 UPDATE 里改 JSON 列的一部分：换值、去掉、合并、追加" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const p = refs.pref;
    _ = try chain.insert(fixture.Pref).values(fixture.Pref{ .id = 1, .settings = .{ .theme = "light", .profile = .{ .name = "a", .level = 1 }, .tags = &.{"x"} } }).execute(db, arena);
    const S = struct {
        fn settings(e: *fixture.Env) !fixture.Settings {
            return (try chain.from(fixture.Pref).find(e.db, e.arena(), 1)).?.settings;
        }
        fn edit(e: *fixture.Env, v: anytype) !void {
            _ = try chain.update(fixture.Pref).set(.{ .settings = v }).where(.{refs.pref.id.eq(1)}).execute(e.db, e.arena());
        }
    };

    // 嵌套路径上换值：字符串、数字都按 JSON 写进去（不是带引号的文字）
    try S.edit(&env, p.settings.jsonSet(.{ .profile, .level }, 2));
    try S.edit(&env, p.settings.jsonSet(.{ .profile, .name }, "it's \"b\""));
    var s = try S.settings(&env);
    try expectEqualStrings("it's \"b\"", s.profile.?.name.?);
    try expectEqual(2, s.profile.?.level.?);

    try S.edit(&env, p.settings.jsonAppend(.{.tags}, "y"));
    s = try S.settings(&env);
    try expectEqual(2, s.tags.len);
    try expectEqualStrings("y", s.tags[1]);

    try S.edit(&env, p.settings.jsonRemove(.{ .profile, .level }));
    s = try S.settings(&env);
    try expectEqual(null, s.profile.?.level);

    // 浅合并：给出的顶层键整个换掉
    try S.edit(&env, p.settings.jsonMerge(.{ .theme = "dark", .tags = @as([]const []const u8, &.{}) }));
    s = try S.settings(&env);
    try expectEqualStrings("dark", s.theme);
    try expectEqual(0, s.tags.len);
    try expectEqualStrings("it's \"b\"", s.profile.?.name.?);

    // 一次改几处：结果还是这一列，能接着改（这边新增）
    try S.edit(&env, p.settings.jsonRemove(.{.profile}).jsonAppend(.{.tags}, "z"));
    s = try S.settings(&env);
    try expectEqual(null, s.profile);
    try expectEqualStrings("z", s.tags[0]);
}

fn orderIds(env: *fixture.Env, cond: anytype) ![]const i32 {
    const rows = try chain.from(fixture.JOrder).where(.{cond}).orderBy(.{refs.j_order.id}).select(struct { id: i32 }, .{}).toList(env.db, env.arena());
    const out = try env.arena().alloc(i32, rows.len);
    for (out, rows) |*o, r| o.* = r.id;
    return out;
}

// suite.ts:869
test "jsonSome：JSON 数组里有一个元素同时满足这些条件" {
    var env = try fixture.open();
    defer env.deinit();
    const o = refs.j_order;
    const rows = [_]fixture.JOrder{
        .{ .id = 1, .body = .{ .items = &.{ .{ .sku = "A1", .qty = 1 }, .{ .sku = "B2", .qty = 5 } } } },
        .{ .id = 2, .body = .{ .items = &.{.{ .sku = "A1", .qty = 3 }}, .meta = .{ .lines = &.{.{ .sku = "Z9" }} } } },
        .{ .id = 3, .body = .{} },
    };
    _ = try chain.insert(fixture.JOrder).values(@as([]const fixture.JOrder, &rows)).execute(env.db, env.arena());
    // 同一个元素同时满足两个条件（不是「有 A1、另有 qty > 2」）
    try std.testing.expectEqualSlices(i32, &.{2}, try orderIds(&env, o.body.jsonSome(.{.items}, .{ chain.elemText(.sku).eq("A1"), chain.elemNum(.qty).gt(2) })));
    try std.testing.expectEqualSlices(i32, &.{ 1, 2 }, try orderIds(&env, o.body.jsonSome(.{.items}, .{chain.elemNum(.qty).ge(1)})));
    // 嵌套路径；路径不存在的行为假
    try std.testing.expectEqualSlices(i32, &.{2}, try orderIds(&env, o.body.jsonSome(.{ .meta, .lines }, .{chain.elemText(.sku).eq("Z9")})));
}

// suite.ts:3610
test "JSON 函数：取元素、取文字、长度、有没有" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const u = refs.user;
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { tags: ?[]const []const u8, first: ?[]const u8, has: bool, len: ?i64 }, .{
        .tags = u.attrs.json(.{.tags}),
        .first = u.attrs.jsonText(.{ .tags, 0 }),
        .has = u.attrs.jsonHas(.{ .tags, 0 }),
        .len = u.attrs.jsonLength(.{.tags}),
    }).toList(db, arena);
    try expectEqualStrings("vip", rows[0].tags.?[0]);
    try expectEqualStrings("vip", rows[0].first.?);
    try std.testing.expect(rows[0].has);
    try expectEqual(1, rows[0].len.?);
    for (rows[1..]) |r| {
        try expectEqual(0, r.tags.?.len);
        try expectEqual(null, r.first);
        try std.testing.expect(!r.has);
        try expectEqual(0, r.len.?);
    }
    const vip = try chain.from(fixture.User).where(.{u.attrs.jsonText(.{ .tags, 0 }).eq("vip")}).select(struct { name: []const u8 }, .{}).toList(db, arena);
    try expectEqual(1, vip.len);
    try expectEqualStrings("alice", vip[0].name);
}

fn topics() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    const rows = [_]struct { extra: fixture.Extra }{
        .{ .extra = .{ .code = "200", .success = true, .profile = .{ .age = 18, .tags = &.{ "a", "b" } }, .items = &.{ .{ .name = "Jack", .qty = 2 }, .{ .name = "Rose", .qty = 1 } } } },
        .{ .extra = .{ .code = "500", .success = false, .profile = .{ .age = 30, .tags = &.{} }, .items = &.{} } },
    };
    _ = try chain.insert(fixture.Topic).values(@as([]const @TypeOf(rows[0]), &rows)).execute(env.db, env.arena());
    return env;
}

// test/test/json-functions.test.ts:47
test "JSON 按字段、数组下标取值：数字、布尔有类型，元素解码成路径上的 Zig 类型" {
    var env = try topics();
    defer env.deinit();
    const t = refs.topic;
    const Item = @typeInfo(@FieldType(fixture.Extra, "items")).pointer.child;
    const Prof = @FieldType(fixture.Extra, "profile");
    const rows = try chain.from(fixture.Topic).orderBy(.{t.id}).select(struct {
        code: ?[]const u8,
        ok: ?bool,
        age: ?f64,
        first_item: ?Item,
        first_name: ?[]const u8,
        items: ?i64,
        profile: ?Prof,
    }, .{
        .code = t.extra.jsonText(.{.code}),
        .ok = t.extra.jsonBoolean(.{.success}),
        .age = t.extra.jsonNumber(.{ .profile, .age }),
        .first_item = t.extra.json(.{ .items, 0 }),
        .first_name = t.extra.jsonText(.{ .items, 0, .name }),
        .items = t.extra.jsonLength(.{.items}),
        .profile = t.extra.json(.{.profile}),
    }).toList(env.db, env.arena());
    try expectEqualStrings("200", rows[0].code.?);
    try expectEqual(true, rows[0].ok.?);
    try expectEqual(18, rows[0].age.?);
    try expectEqualStrings("Jack", rows[0].first_item.?.name);
    try expectEqual(2, rows[0].first_item.?.qty);
    try expectEqualStrings("Jack", rows[0].first_name.?);
    try expectEqual(2, rows[0].items.?);
    try expectEqual(18, rows[0].profile.?.age);
    try expectEqualStrings("b", rows[0].profile.?.tags[1]);
    try expectEqual(null, rows[1].first_item);
    try expectEqual(false, rows[1].ok.?);
}

// test/test/json-functions.test.ts:75
test "JSON 取值用在条件里：字段等于、数字比较、数组里的对象、有没有" {
    var env = try topics();
    defer env.deinit();
    const t = refs.topic;
    const rows = try chain.from(fixture.Topic).where(.{
        t.extra.jsonText(.{.code}).eq("200"),
        t.extra.jsonNumber(.{ .profile, .age }).lt(20),
        t.extra.jsonText(.{ .items, 0, .name }).eq("Jack"),
        t.extra.jsonHas(.{ .profile, .tags, 1 }),
    }).select(struct { id: i32 }, .{}).toList(env.db, env.arena());
    try expectEqual(1, rows.len);
    try expectEqual(1, rows[0].id);
}

// test/test/json-schema.test.ts:28
test "自己校验的 JSON 列：合法的值往返" {
    var env = try fixture.open();
    defer env.deinit();
    _ = try chain.insert(fixture.Account).values(.{ .profile = fixture.Profile{ .tags = &.{"a"}, .level = 2 } }).execute(env.db, env.arena());
    const row = try chain.from(fixture.Account).single(env.db, env.arena());
    try expectEqualStrings("a", row.profile.tags[0]);
    try expectEqual(2, row.profile.level);
}

// test/test/json-schema.test.ts:38
test "自己校验的 JSON 列：写入不合法的值时报错，不写" {
    var env = try fixture.open();
    defer env.deinit();
    try std.testing.expectError(error.InvalidLevel, chain.insert(fixture.Account).values(.{ .profile = fixture.Profile{ .tags = &.{"a"}, .level = -1 } }).execute(env.db, env.arena()));
    try expectEqual(0, try chain.from(fixture.Account).count(env.db, env.arena()));
}

// test/test/json-schema.test.ts:49
test "自己校验的 JSON 列：库里的值不合法时读出报错" {
    var env = try fixture.open();
    defer env.deinit();
    try env.exec("INSERT INTO t_account (profile) VALUES ('{\"tags\":[],\"level\":-5}')");
    try std.testing.expectError(error.InvalidLevel, chain.from(fixture.Account).toList(env.db, env.arena()));
    // 类型对不上时是解码错误
    try env.exec("UPDATE t_account SET profile = '{\"tags\":\"oops\",\"level\":1}'");
    try std.testing.expect(std.meta.isError(chain.from(fixture.Account).toList(env.db, env.arena())));
}
