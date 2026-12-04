//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 column rules 组（提交 817d60b）。
//! 另有 `test/test/crypto.test.ts` 的加密列、`test/test/sql-convert.test.ts` 的 sqlConvert。
//! 只插入的列是实体上的 `pub const insert_only = .{.created_by};`，set 里写它是编译错误。
//! 和原版的不同：枚举是 Zig 的枚举，写不进不认识的值（只剩读出时的检查）；加密列是列类型（`orm.Encrypted` 或自己写的，
//! 条件里的值由列类型的 `encodeOperand` 加密），密钥在运行期登记；不可分段的加密列上按字面找是编译错误；
//! sqlConvert 是实体上的 `sql_convert`（SQL 模板），PG 的 RETURNING 能带表达式，返回的是转换后的值（原版报错）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Doc = fixture.Doc;
const d = refs.doc;

const NewDoc = struct { title: []const u8, created_by: []const u8, secret: fixture.Secret };

fn doc(title: []const u8) NewDoc {
    return .{ .title = title, .created_by = "ann", .secret = .{ .text = "hello" } };
}

// suite.ts:3016 ignores the version when asked and guards deletes by version (official VersionTest)
test "ignoreVersion；带版本的删除" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(@as([]const NewDoc, &.{ doc("a"), doc("b") })).execute(db, arena);
    const rows = try chain.from(Doc).orderBy(.{d.id}).toList(db, arena);
    const a = rows[0];
    const b = rows[1];
    // ignoreVersion：表达式更新不换版本，entity(row) 不要求、也不带版本条件
    _ = try chain.update(Doc).set(.{ .title = "a1" }).where(.{d.id.eq(a.id)}).ignoreVersion().execute(db, arena);
    var stale = a;
    stale.title = "a2";
    stale.version = 41;
    _ = try chain.update(Doc).ignoreVersion().entity(stale).execute(db, arena);
    const after = (try chain.from(Doc).find(db, arena, a.id)).?;
    try expectEqualStrings("a2", after.title);
    try expectEqual(0, after.version);
    // 带版本的删除：版本不对报错，对了才删（逻辑删除顺带换版本）
    var wrong = b;
    wrong.version = 7;
    try std.testing.expectError(error.VersionConflict, chain.delete(Doc).entity(wrong).execute(db, arena));
    try expectEqual(1, try chain.delete(Doc).entity(b).execute(db, arena));
    const removed = (try chain.from(Doc).without(.soft_delete).find(db, arena, b.id)).?;
    try std.testing.expect(removed.deleted);
    try expectEqual(1, removed.version);
}

// suite.ts:3055 never updates insert-only columns
test "只插入的列不更新" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(doc("a")).execute(db, arena);
    // set 里写它是编译错误（compile_errors.zig）；整行更新不写它
    var row = try chain.from(Doc).single(db, arena);
    row.title = "a2";
    row.created_by = "bob";
    _ = try chain.update(Doc).entity(row).execute(db, arena);
    try expectEqualStrings("ann", (try chain.from(Doc).single(db, arena)).created_by);
}

// suite.ts:2828 turns delete into an update and hides soft-deleted rows
test "delete 改写成把删除标记设上，删掉的行查不到、改不到；hardDelete 才是物理删除" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const docs = [_]NewDoc{ doc("a"), doc("b"), doc("c") };
    _ = try chain.insert(Doc).values(@as([]const NewDoc, &docs)).execute(db, arena);
    try expectEqual(1, try chain.delete(Doc).where(.{d.id.eq(1)}).execute(db, arena));
    try expectEqual(2, try chain.from(Doc).count(db, arena));
    // 单条语句关掉过滤，能看到被逻辑删除的行
    const all = try chain.from(Doc).without(.soft_delete).orderBy(.{d.id}).toList(db, arena);
    for ([_]struct { []const u8, bool }{ .{ "a", true }, .{ "b", false }, .{ "c", false } }, all) |e, r| {
        try expectEqualStrings(e[0], r.title);
        try expectEqual(e[1], r.deleted);
    }
    // 已经删除的行读不到，再删一次什么也没做；更新也碰不到它
    try expectEqual(0, try chain.delete(Doc).where(.{d.id.eq(1)}).execute(db, arena));
    try expectEqual(0, try chain.update(Doc).set(.{ .title = "x" }).where(.{d.id.eq(1)}).execute(db, arena));
    try expectEqual(1, try chain.delete(Doc).where(.{d.id.eq(1)}).hardDelete().execute(db, arena));
    try expectEqual(2, try chain.from(Doc).without(.soft_delete).count(db, arena));
}

// suite.ts:2884 fills client defaults on insert and update-time values on update
test "插入时按规则填值、更新时按规则写，显式给了的用给的" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    // 原版一次插两行、第二行多给 token；Zig 里一批的行是同一个类型，分两次插
    _ = try chain.insert(Doc).values(doc("a")).execute(db, arena);
    _ = try chain.insert(Doc).values(.{ .title = "b", .created_by = "ann", .secret = fixture.Secret{ .text = "hello" }, .token = "mine" }).execute(db, arena);
    const rows = try chain.from(Doc).orderBy(.{d.id}).toList(db, arena);
    try expectEqual(2, rows.len);
    for ([_][]const u8{ "tok", "mine" }, rows) |token, r| {
        try expectEqualStrings(token, r.token);
        try expectEqual(fixture.DocStatus.draft, r.status);
        try expectEqual(false, r.deleted);
        try expectEqual(0, r.version);
        try expectEqual(null, r.updated_at);
    }
    _ = try chain.update(Doc).set(.{ .title = "a2" }).where(.{d.id.eq(1)}).execute(db, arena);
    const a = (try chain.from(Doc).find(db, arena, 1)).?;
    try expectEqualStrings("2026-05-06T07:08:09.000Z", try arena.print("{f}", .{a.updated_at.?}));
    const given = try orm.DateTime.parse("2030-01-01T00:00:00.000Z");
    _ = try chain.update(Doc).set(.{ .title = "b2", .updated_at = given }).where(.{d.id.eq(2)}).execute(db, arena);
    try expectEqual(given, (try chain.from(Doc).find(db, arena, 2)).?.updated_at.?);
}

// suite.ts:2954 guards updates by version and bumps it on every update
test "按版本守住整行更新，每次更新版本加一" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(doc("a")).execute(db, arena);
    const stale = (try chain.from(Doc).first(db, arena)).?;
    try expectEqual(0, stale.version);
    var first = stale;
    first.title = "first";
    _ = try chain.update(Doc).entity(first).execute(db, arena);
    try expectEqual(1, (try chain.from(Doc).first(db, arena)).?.version);
    // 还拿着版本 0 的旧数据去更新：条件不满足，一行也没改到
    var second = stale;
    second.title = "second";
    try std.testing.expectError(error.VersionConflict, chain.update(Doc).entity(second).execute(db, arena));
    try expectEqualStrings("first", (try chain.from(Doc).first(db, arena)).?.title);
    // 表达式更新没有版本条件，但同样让版本加 1，别人手里的旧版本随之失效
    _ = try chain.update(Doc).set(.{ .title = "third" }).where(.{d.id.eq(1)}).execute(db, arena);
    try expectEqual(2, (try chain.from(Doc).first(db, arena)).?.version);
}

// suite.ts:2933 validates enum values on write and read
test "枚举列：库里被写进了不认识的值时读出报错" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(.{ .title = "a", .created_by = "ann", .secret = fixture.Secret{ .text = "hello" }, .status = fixture.DocStatus.published }).execute(db, arena);
    try expectEqual(fixture.DocStatus.published, (try chain.from(Doc).single(db, arena)).status);
    try env.exec("UPDATE t_doc SET status = 'weird'");
    try std.testing.expectError(error.InvalidEnum, chain.from(Doc).toList(db, arena));
}

// suite.ts:2983 merges versioned updates and still encodes encrypted columns
test "批量更新合成一条时也按版本守住、照样加密" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(@as([]const NewDoc, &.{ doc("a"), doc("b") })).execute(db, arena);
    const docs = try chain.from(Doc).orderBy(.{d.id}).toList(db, arena);
    const changed = try arena.dupe(Doc, docs);
    for (changed) |*x| {
        x.secret = .{ .text = try arena.print("new {s}", .{x.title}) };
        x.title = try arena.print("{s}!", .{x.title});
    }
    try expectEqual(2, try chain.update(Doc).entities(changed).batch().execute(db, arena));
    const after = try chain.from(Doc).orderBy(.{d.id}).toList(db, arena);
    for ([_][2][]const u8{ .{ "a!", "new a" }, .{ "b!", "new b" } }, after) |w, x| {
        try expectEqualStrings(w[0], x.title);
        try expectEqualStrings(w[1], x.secret.text);
        try expectEqual(1, x.version);
    }
    // 还拿着版本 0：两行都没改到
    try std.testing.expectError(error.VersionConflict, chain.update(Doc).entities(docs).batch().execute(db, arena));
}

// suite.ts:3075 encrypts transparently, including in equality conditions
test "透明加密：库里是密文，读出是明文，相等条件里的值也加密" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Doc).values(doc("a")).execute(db, arena);
    const raw = try db.query(arena, "SELECT secret FROM t_doc", &.{});
    try expectEqualStrings("uryyb", raw[0][0].text);
    try expectEqualStrings("hello", (try chain.from(Doc).single(db, arena)).secret.text);
    try expectEqual(1, try chain.from(Doc).where(.{d.secret.eq("hello")}).count(db, arena));
}

// crypto.test.ts:47
test "加密列上照常按字面找（可分段的），读出时解密；SM4 的列比相等" {
    try fixture.registerKeys();
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const su = refs.secret_user;
    const User = fixture.SecretUser;
    const P = @FieldType(User, "phone");
    const C = @FieldType(User, "id_card");
    const rows = [_]User{
        .{ .id = 1, .phone = .of("18888888001"), .id_card = .of("330000000000000001") },
        .{ .id = 2, .phone = .of("13900000002"), .id_card = .of("330000000000000002") },
    };
    _ = try chain.insert(User).values(@as([]const User, &rows)).execute(db, arena);
    const raw = try db.query(arena, "SELECT phone FROM t_secret_user WHERE id = 1", &.{});
    try std.testing.expect(!std.mem.eql(u8, raw[0][0].text, "18888888001"));
    // 原版的 like('8888') 是包含；这边 like 是原样的模式，加密列上写 contains
    const found = try chain.from(User).where(.{su.phone.contains("8888")}).toList(db, arena);
    try expectEqual(1, found.len);
    try std.testing.expect(found[0].phone.eql(P.of("18888888001")));
    try std.testing.expect(found[0].id_card.eql(C.of("330000000000000001")));
    const by_prefix = try chain.from(User).where(.{su.phone.startsWith("1390")}).select(struct { id: i32 }, .{}).toList(db, arena);
    try expectEqual(1, by_prefix.len);
    try expectEqual(2, by_prefix[0].id);
    // 这边新增：不可分段的列比相等、和一组值比
    try expectEqual(1, try chain.from(User).where(.{su.id_card.eq("330000000000000002")}).count(db, arena));
    try expectEqual(2, try chain.from(User).where(.{su.phone.in(.{ "18888888001", "13900000002" })}).count(db, arena));
}

const Contact = fixture.Contact;
const ct = refs.contact;

// sql-convert.test.ts:29
test "sqlConvert：写入经 write 转换，读出、条件、排序都用 read 转换后的值" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const rows = [_]struct { name: []const u8, phone: []const u8 }{ .{ .name = "a", .phone = "138-0000" }, .{ .name = "b", .phone = "139-1111" } };
    _ = try chain.insert(Contact).values(@as([]const @TypeOf(rows[0]), &rows)).execute(db, arena);
    const stored = try db.query(arena, "SELECT phone FROM t_contact ORDER BY id", &.{});
    try expectEqualStrings("3133382D30303030", stored[0][0].text);
    try expectEqualStrings("3133392D31313131", stored[1][0].text);
    const found = try chain.from(Contact).where(.{ct.phone.startsWith("139")}).orderBy(.{ct.phone}).select(struct { name: []const u8, phone: []const u8 }, .{}).toList(db, arena);
    try expectEqual(1, found.len);
    try expectEqualStrings("b", found[0].name);
    try expectEqualStrings("139-1111", found[0].phone);
    try expectEqualStrings("138-0000", (try chain.from(Contact).find(db, arena, 1)).?.phone);
    _ = try chain.update(Contact).set(.{ .phone = "137-2222" }).where(.{ct.phone.eq("138-0000")}).execute(db, arena);
    try expectEqualStrings("137-2222", (try chain.from(Contact).find(db, arena, 1)).?.phone);
}

// sql-convert.test.ts:59
test "sqlConvert：upsert 认得转换过的列；RETURNING 返回转换后的值" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    _ = try chain.insert(Contact).values(.{ .name = "a", .phone = "1" }).execute(db, arena);
    _ = try chain.insert(Contact).values(.{ .name = "a", .phone = "2" }).onConflict(.{ct.name}).merge(.{ct.phone}).execute(db, arena);
    try expectEqualStrings("2", (try chain.from(Contact).find(db, arena, 1)).?.phone);
    // 原版 returning('phone') 报错、returnEntity 改为插入后查回；PG 的 RETURNING 写得了 read 的表达式
    const inserted = try chain.insert(Contact).values(.{ .name = "c", .phone = "4" }).returning(Contact).execute(db, arena);
    // 上面那次 upsert 已经用掉一个自增值
    try expectEqual(3, inserted[0].id);
    try expectEqualStrings("c", inserted[0].name);
    try expectEqualStrings("4", inserted[0].phone);
}
