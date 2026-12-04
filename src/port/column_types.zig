//! 移植自 easy-query-ts（提交 817d60b）：数组列（`packages/pg/test/arrays.ts`、`pg/test/sql.test.ts`、`test/test/array.test.ts`）、
//! 扩展列类型（suite.ts「extension column types」「root aggregates, decimal arithmetic」）、uuid（`test/test/uuid.test.ts`）、
//! 参数按列类型编码（`test/test/sqlite.sql.test.ts`）。
//! 和原版的不同：扩展类型是这边自己的列类型（orm.Decimal、i64、orm.Date、orm.LocalDateTime、orm.DateTime、orm.Time、orm.Bytes）；
//! 时刻只有 UTC（不支持带时区名的 ZonedDateTime，自己定的）；数组只做 PG（没有「别的方言报不支持」），也没有迁移的 planSync。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const sql = @import("../orm/sql.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Article = fixture.Article;
const Ext = fixture.Ext;
const Price = orm.Decimal(10, 2);
const Amount = orm.Decimal(20, 2);

fn articleIds(env: *fixture.Env, cond: anytype) ![]const i32 {
    const rows = try chain.from(Article).where(.{cond}).orderBy(.{refs.article.id}).select(struct { id: i32 }, .{}).toList(env.db, env.arena());
    const out = try env.arena().alloc(i32, rows.len);
    for (out, rows) |*o, r| o.* = r.id;
    return out;
}

// pg/test/arrays.ts:22
test "数组列：各种元素类型往返，has / hasAll / hasAny / arrayLength 过滤" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    const a = refs.article;
    const stamp = try orm.DateTime.parse("2026-03-04T05:06:07.008Z");
    const uuid = try orm.Uuid.parse("0192f3a4-1b2c-7d8e-9f01-23456789abcd");
    const rows = [_]Article{
        .{
            .id = 1,
            .tags = .of(&.{ "orm", "a \"quoted\", tag", "NULL" }),
            .scores = .of(&.{ 3, null, 5 }),
            .days = .of(&.{ try orm.Date.parse("2026-01-02"), try orm.Date.parse("2026-12-31") }),
            .stamps = .of(&.{stamp}),
            .bigs = .of(&.{9007199254740993}),
            .prices = .of(&.{ try Price.parse("12.50"), try Price.parse("0.01") }),
            .uuids = .of(&.{uuid}),
        },
        .{ .id = 2, .tags = .of(&.{}), .scores = .of(&.{}), .days = .of(&.{}), .stamps = .of(&.{}), .bigs = .of(&.{}), .prices = .of(&.{}), .uuids = null },
    };
    _ = try chain.insert(Article).values(@as([]const Article, &rows)).execute(env.db, arena);
    const back = try chain.from(Article).orderBy(.{a.id}).toList(env.db, arena);
    // 'NULL' 文字和真正的 NULL 分得开，引号、逗号原样
    try std.testing.expect(back[0].tags.eql(rows[0].tags));
    try std.testing.expect(back[0].scores.eql(rows[0].scores));
    try std.testing.expect(back[0].days.eql(rows[0].days));
    try std.testing.expect(back[0].stamps.eql(rows[0].stamps));
    try std.testing.expect(back[0].bigs.eql(rows[0].bigs));
    try expectEqualStrings("12.50", try arena.print("{f}", .{back[0].prices.items[0]}));
    try expectEqualStrings("0192f3a4-1b2c-7d8e-9f01-23456789abcd", try arena.print("{f}", .{back[0].uuids.?.items[0]}));
    try expectEqual(0, back[1].tags.items.len);
    try expectEqual(null, back[1].uuids);

    try std.testing.expectEqualSlices(i32, &.{1}, try articleIds(&env, a.tags.has("orm")));
    try std.testing.expectEqualSlices(i32, &.{1}, try articleIds(&env, a.tags.hasAll(&.{ "orm", "NULL" })));
    try std.testing.expectEqualSlices(i32, &.{1}, try articleIds(&env, a.tags.hasAny(&.{ "x", "NULL" })));
    try std.testing.expectEqualSlices(i32, &.{1}, try articleIds(&env, a.days.has(try orm.Date.parse("2026-12-31"))));
    try std.testing.expectEqualSlices(i32, &.{2}, try articleIds(&env, a.tags.arrayLength().eq(0)));
    const lens = try chain.from(Article).orderBy(.{a.id}).select(struct { n: ?i64 }, .{ .n = a.scores.arrayLength() }).toList(env.db, arena);
    try expectEqual(3, lens[0].n.?);
    try expectEqual(0, lens[1].n.?);

    _ = try chain.update(Article).set(.{ .tags = orm.Array([]const u8).of(&.{"changed"}) }).where(.{a.id.eq(2)}).execute(env.db, arena);
    const changed = (try chain.from(Article).find(env.db, arena, 2)).?;
    try std.testing.expect(changed.tags.eql(.of(&.{"changed"})));
}

// pg/test/sql.test.ts:144
test "数组列：建表是元素类型加 []，条件是 ANY、@>、&&、cardinality" {
    const ddl = orm.ddl.createTable(Article, .postgres);
    try std.testing.expect(std.mem.find(u8, ddl, "tags text[] NOT NULL") != null);
    try std.testing.expect(std.mem.find(u8, ddl, "scores integer[] NOT NULL") != null);
    try std.testing.expect(std.mem.find(u8, ddl, "uuids uuid[],") != null or std.mem.endsWith(u8, ddl, "uuids uuid[])"));
    const a = refs.article;
    try fixture.expectSql(
        chain.from(Article).where(.{ a.tags.has("a"), a.tags.hasAll(&.{ "a", "b" }), a.tags.hasAny(&.{"c"}), a.scores.arrayLength().gt(1) }).select(struct { id: i32 }, .{}),
        .{},
        "SELECT t0.id AS id FROM t_article t0 WHERE ($1 = ANY(t0.tags)) AND (t0.tags @> $2) AND (t0.tags && $3) AND cardinality(t0.scores) > $4",
        &.{ .{ .text = "a" }, .{ .text = "{a,b}" }, .{ .text = "{c}" }, .{ .int = 1 } },
    );
}

// test/test/array.test.ts:8
test "数组字面量：引号、反斜杠、逗号、NULL 与 \"NULL\" 文字，多维的报错" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const T = orm.Array(?[]const u8);
    const v = try T.fromSql(.{ .text = "{a,\"b,c\",\"x\\\"y\",\"back\\\\slash\",NULL,\"NULL\"}" }, arena);
    try std.testing.expect(v.eql(.of(&.{ "a", "b,c", "x\"y", "back\\slash", null, "NULL" })));
    try expectEqual(0, (try T.fromSql(.{ .text = "{}" }, arena)).items.len);
    try std.testing.expectError(error.MultiDimensionalArray, T.fromSql(.{ .text = "{{1,2},{3,4}}" }, arena));
    // 写回去是同样的字面量
    try expectEqualStrings("{a,\"b,c\",\"x\\\"y\",\"back\\\\slash\",NULL,\"NULL\"}", (try v.toSql(arena)).text);
}

// test/test/array.test.ts:23
test "数组的元素按元素的列类型编解码：读出的日期时间文字、写入的时刻、驱动给的一组值" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const T = orm.Array(orm.DateTime);
    const d = try T.fromSql(.{ .text = "{\"2026-03-04 05:06:07.008\"}" }, arena);
    try expectEqualStrings("2026-03-04T05:06:07.008Z", try arena.print("{f}", .{d.items[0]}));
    try expectEqualStrings("{2026-03-04T05:06:07.008Z}", (try d.toSql(arena)).text);
    const ints = try orm.Array(i32).fromSql(.{ .list = &.{ .{ .int = 1 }, .{ .int = 2 } } }, arena);
    try std.testing.expectEqualSlices(i32, &.{ 1, 2 }, ints.items);
}

fn extRow(amount: []const u8, big: i64) !struct { amount: Amount, big: i64, day: orm.Date, starts_at: orm.LocalDateTime, at: orm.DateTime, clock: orm.Time, raw: orm.Bytes } {
    return .{
        .amount = try Amount.parse(amount),
        .big = big,
        .day = try orm.Date.parse("2026-01-02"),
        .starts_at = .fromCivil(2026, 1, 2, 3, 4, 5, 6000),
        .at = try orm.DateTime.parse("2026-01-02T03:04:05.006Z"),
        .clock = .of(8, 30, 15),
        .raw = .{ .bytes = &.{ 0, 1, 2, 254, 255 } },
    };
}

fn insertExt(env: *fixture.Env, rows: anytype) !void {
    _ = try chain.insert(Ext).values(@as([]const @TypeOf(rows[0]), &rows)).execute(env.db, env.arena());
}

// suite.ts:1084
test "扩展列类型往返：定点小数、64 位整数、日期、不带时区的日期时间、时刻、一天里的时间、二进制" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    // 2^53 + 1：双精度表示不了，往返后必须一模一样
    try insertExt(&env, [_]@TypeOf(try extRow("0", 0)){try extRow("10.50", 9007199254740993)});
    const back = try chain.from(Ext).single(env.db, arena);
    try expectEqualStrings("10.50", try arena.print("{f}", .{back.amount}));
    try expectEqual(9007199254740993, back.big);
    try expectEqualStrings("2026-01-02", try arena.print("{f}", .{back.day}));
    try expectEqualStrings("2026-01-02T03:04:05.006", try arena.print("{f}", .{back.starts_at}));
    try expectEqualStrings("2026-01-02T03:04:05.006Z", try arena.print("{f}", .{back.at}));
    try expectEqualStrings("08:30:15", try arena.print("{f}", .{back.clock}));
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 254, 255 }, back.raw.bytes);
}

// suite.ts:1105
test "扩展列类型上比较、过滤，取年月日" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const e = refs.ext;
    try insertExt(&env, [_]@TypeOf(try extRow("0", 0)){ try extRow("10.50", 9007199254740993), try extRow("0.25", 1) });
    try expectEqual(1, try chain.from(Ext).where(.{e.amount.gt(try Amount.parse("5"))}).count(db, arena));
    try expectEqual(1, try chain.from(Ext).where(.{e.big.eq(9007199254740993)}).count(db, arena));
    try expectEqual(2, try chain.from(Ext).where(.{e.day.ge(try orm.Date.parse("2026-01-02"))}).count(db, arena));
    try expectEqual(0, try chain.from(Ext).where(.{e.day.gt(try orm.Date.parse("2026-01-02"))}).count(db, arena));
    try expectEqual(2, try chain.from(Ext).where(.{e.starts_at.eq(orm.LocalDateTime.fromCivil(2026, 1, 2, 3, 4, 5, 6000))}).count(db, arena));
    try expectEqual(2, try chain.from(Ext).where(.{e.at.eq(try orm.DateTime.parse("2026-01-02T03:04:05.006Z"))}).count(db, arena));
    const parts = (try chain.from(Ext).select(struct { y: i32, m: i32, d: i32 }, .{ .y = e.day.year(), .m = e.starts_at.month(), .d = e.at.day() }).first(db, arena)).?;
    try expectEqual(2026, parts.y);
    try expectEqual(1, parts.m);
    try expectEqual(2, parts.d);
}

// suite.ts:1161
test "定点小数和 64 位整数上的精确算术和聚合" {
    var env = try fixture.open();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const e = refs.ext;
    // 浮点算 0.1 + 0.2 会得到 0.30000000000000004；定点小数不会
    try insertExt(&env, [_]@TypeOf(try extRow("0", 0)){ try extRow("0.10", 9007199254740993), try extRow("0.20", 2) });
    try expectEqualStrings("0.30", try arena.print("{f}", .{(try chain.from(Ext).sum(db, arena, e.amount)).?}));
    try std.testing.expectApproxEqAbs(0.15, (try chain.from(Ext).avg(db, arena, e.amount)).?, 1e-9);
    try expectEqualStrings("0.20", try arena.print("{f}", .{(try chain.from(Ext).max(db, arena, e.amount)).?}));
    const rows = try chain.from(Ext).orderBy(.{e.id}).select(struct { doubled: Amount, shifted: Amount, next: i64 }, .{
        .doubled = e.amount.times(2),
        .shifted = e.amount.plus(try Amount.parse("1.05")),
        .next = e.big.plus(1),
    }).toList(db, arena);
    try expectEqualStrings("0.20", try arena.print("{f}", .{rows[0].doubled}));
    try expectEqualStrings("1.15", try arena.print("{f}", .{rows[0].shifted}));
    try expectEqual(9007199254740994, rows[0].next);
    try expectEqualStrings("0.40", try arena.print("{f}", .{rows[1].doubled}));
    try expectEqualStrings("1.25", try arena.print("{f}", .{rows[1].shifted}));
    try expectEqual(3, rows[1].next);
    try expectEqual(9007199254740995, (try chain.from(Ext).sum(db, arena, e.big)).?);
    _ = try chain.update(Ext).set(.{ .amount = e.amount.times(3) }).where(.{e.big.eq(2)}).execute(db, arena);
    try expectEqualStrings("0.60", try arena.print("{f}", .{(try chain.from(Ext).where(.{e.big.eq(2)}).single(db, arena)).amount}));
}

// suite.ts:1206
test "日期列加天数、相差天数" {
    var env = try fixture.open();
    defer env.deinit();
    const e = refs.ext;
    try insertExt(&env, [_]@TypeOf(try extRow("0", 0)){try extRow("1.00", 1)});
    const r = try chain.from(Ext).select(struct { plus: i32, diff: i32 }, .{
        .plus = e.day.addDays(30).month(),
        .diff = e.day.diffDays(try orm.Date.parse("2025-12-31")),
    }).single(env.db, env.arena());
    try expectEqual(2, r.plus);
    try expectEqual(2, r.diff);
}

// suite.ts:3997
test "小数列上的算术：和数字、小数文字、别的列" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const p = refs.post;
    const rows = try chain.from(fixture.Post).orderBy(.{p.id}).select(struct { doubled: fixture.Amount, plus_text: fixture.Amount, self: fixture.Amount }, .{
        .doubled = p.amount.times(2),
        .plus_text = p.amount.plus("0.50"),
        .self = p.amount.minus(p.amount),
    }).toList(db, arena);
    const want = [_][3][]const u8{ .{ "21.00", "11.00", "0.00" }, .{ "4000.00", "2000.50", "0.00" }, .{ "2.50", "1.75", "0.00" }, .{ "6.00", "3.50", "0.00" } };
    for (want, rows) |w, r| {
        try expectEqualStrings(w[0], try arena.print("{f}", .{r.doubled}));
        try expectEqualStrings(w[1], try arena.print("{f}", .{r.plus_text}));
        try expectEqualStrings(w[2], try arena.print("{f}", .{r.self}));
    }
    _ = try chain.update(fixture.Post).set(.{ .amount = p.amount.plus(1) }).where(.{p.id.eq(3)}).execute(db, arena);
    try expectEqualStrings("2.25", try arena.print("{f}", .{(try chain.from(fixture.Post).where(.{p.id.eq(3)}).single(db, arena)).amount}));
}

// test/test/sqlite.sql.test.ts:47
test "参数按列类型编码：时刻是 UTC 的微秒数" {
    const u = refs.user;
    try fixture.expectSql(
        chain.from(fixture.User).where(.{u.created_at.ge(try orm.DateTime.parse("2026-01-01T00:00:00Z"))}).select(struct { id: i64 }, .{}),
        .{},
        "SELECT t0.id AS id FROM t_user t0 WHERE t0.created_at >= $1",
        &.{.{ .int = 1767225600000000 }},
    );
}

// test/test/uuid.test.ts:10
test "uuid：读出时文字转小写、16 个字节转成标准写法，格式不对报错" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try orm.Uuid.fromSql(.{ .text = "0192F3A4-1B2C-7D8E-9F01-23456789ABCD" }, arena);
    try expectEqualStrings("0192f3a4-1b2c-7d8e-9f01-23456789abcd", try arena.print("{f}", .{a}));
    const bytes = [16]u8{ 0x01, 0x92, 0xf3, 0xa4, 0x1b, 0x2c, 0x7d, 0x8e, 0x9f, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd };
    try std.testing.expect(a.eql(try orm.Uuid.fromSql(.{ .text = &bytes }, arena)));
    try std.testing.expectError(error.InvalidUuid, orm.Uuid.parse("not-a-uuid"));
    try std.testing.expectError(error.TypeMismatch, orm.Uuid.fromSql(.{ .text = &@as([8]u8, @splat(0)) }, arena));
}

// test/test/uuid.test.ts:21
test "uuidv7：版本与变体位正确，连续生成的严格递增，前 48 位是当前毫秒" {
    const io = std.testing.io;
    var prev = orm.Uuid.v7(io);
    for (0..5000) |_| {
        const id = orm.Uuid.v7(io);
        try expectEqual(0x70, id.bytes[6] & 0xf0);
        try expectEqual(0x80, id.bytes[8] & 0xc0);
        try std.testing.expect(std.mem.order(u8, &prev.bytes, &id.bytes) == .lt);
        prev = id;
    }
    const ms = std.mem.readInt(u48, prev.bytes[0..6], .big);
    const now: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    try std.testing.expect(@abs(now - @as(i64, ms)) < 5000);
}
