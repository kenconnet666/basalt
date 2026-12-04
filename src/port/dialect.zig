//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 dialect parity 组（提交 817d60b）：NULL 安全的相等、dateTrunc、
//! 行锁的 NOWAIT / SKIP LOCKED、ROLLUP / CUBE。INSERT … SELECT、RETURNING 在 P4，mapTables 在 P8。
//! 和原版的不同：ROLLUP 的结果用 orderBy 排（PG 升序时 NULL 排最后），不在内存里排。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const u = refs.user;
const p = refs.post;
const Name = struct { name: []const u8 };

fn expectNames(expected: []const []const u8, rows: []const Name) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.name);
}

// suite.ts:2317 compares null-safely
test "NULL 安全的相等：NULL 和 NULL 相等，普通的 eq 碰到 NULL 不成立" {
    var env = try fixture.seeded();
    defer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const q = chain.from(fixture.User).orderBy(.{u.id}).select(Name, .{});
    try expectNames(&.{"bob"}, try q.where(.{u.age.eqNullSafe(null)}).toList(db, arena));
    try expectNames(&.{"alice"}, try q.where(.{u.age.eqNullSafe(30)}).toList(db, arena));
    const none: ?i32 = null;
    try expectNames(&.{"bob"}, try q.where(.{u.age.eqNullSafe(none)}).toList(db, arena));
    try expectNames(&.{ "alice", "bob", "carol" }, try q.where(.{u.age.eqNullSafe(u.age)}).toList(db, arena));
    try expectNames(&.{ "alice", "carol" }, try q.where(.{u.age.eq(u.age)}).toList(db, arena));
}

// suite.ts:2334 truncates dates to a unit
test "时刻截断到单位的开头，按月分组统计" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    const c = u.created_at;
    // created_at = 2026-01-02 03:04:05.006（星期五）
    const row = try chain.from(fixture.User).where(.{u.name.eq("alice")}).select(struct { year: orm.DateTime, quarter: orm.DateTime, month: orm.DateTime, week: orm.DateTime, day: orm.DateTime, hour: orm.DateTime, minute: orm.DateTime, second: orm.DateTime }, .{
        .year = c.dateTrunc(.year),
        .quarter = c.dateTrunc(.quarter),
        .month = c.dateTrunc(.month),
        .week = c.dateTrunc(.week),
        .day = c.dateTrunc(.day),
        .hour = c.dateTrunc(.hour),
        .minute = c.dateTrunc(.minute),
        .second = c.dateTrunc(.second),
    }).single(env.db, arena);
    const expected = [_][]const u8{ "2026-01-01T00:00:00.000Z", "2026-01-01T00:00:00.000Z", "2026-01-01T00:00:00.000Z", "2025-12-29T00:00:00.000Z", "2026-01-02T00:00:00.000Z", "2026-01-02T03:00:00.000Z", "2026-01-02T03:04:00.000Z", "2026-01-02T03:04:05.000Z" };
    const got = [_]orm.DateTime{ row.year, row.quarter, row.month, row.week, row.day, row.hour, row.minute, row.second };
    for (expected, got) |e, g| try expectEqualStrings(e, try arena.print("{f}", .{g}));
    const by_month = try chain.from(fixture.User).groupBy(.{c.dateTrunc(.month)}).select(struct { month: orm.DateTime, n: i64 }, .{ .month = c.dateTrunc(.month), .n = chain.count() }).toList(env.db, arena);
    try expectEqual(1, by_month.len);
    try expectEqualStrings("2026-01-01T00:00:00.000Z", try arena.print("{f}", .{by_month[0].month}));
    try expectEqual(3, by_month[0].n);
}

// suite.ts:2374 locks rows with NOWAIT and SKIP LOCKED
test "行锁：SKIP LOCKED 跳过被锁的行，NOWAIT 碰到被锁的行立即报错" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    var holder = try env.db.begin();
    defer holder.end();
    _ = try chain.from(fixture.User).where(.{u.id.eq(1)}).forUpdate().toList(&holder, arena);
    {
        var other = try env.db.begin();
        defer other.end();
        const skipped = try chain.from(fixture.User).orderBy(.{u.id}).forUpdateSkipLocked().select(Name, .{}).toList(&other, arena);
        try expectNames(&.{ "bob", "carol" }, skipped);
    }
    {
        var other = try env.db.begin();
        defer other.end();
        try std.testing.expectError(error.PG, chain.from(fixture.User).where(.{u.id.eq(1)}).forUpdateNoWait().toList(&other, arena));
        try expectEqualStrings("55P03", other.last_error.?.code);
    }
    {
        var other = try env.db.begin();
        defer other.end();
        try expectEqual(1, (try chain.from(fixture.User).where(.{u.id.eq(2)}).forUpdateNoWait().toList(&other, arena)).len);
    }
}

// suite.ts:2417 rolls up subtotals and a grand total
test "ROLLUP：每组、小计和总计，grouping 标出总计行" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(fixture.Post).groupBy(.{p.user_id}).rollup().orderBy(.{p.user_id}).select(struct { user_id: ?i64, total: ?fixture.Amount, is_total: i32 }, .{
        .user_id = p.user_id,
        .total = p.amount.sum(),
        .is_total = chain.grouping(p.user_id),
    }).toList(env.db, env.arena());
    try expectEqual(3, rows.len);
    const expected = [_]struct { ?i64, []const u8, i32 }{ .{ 1, "2010.5", 0 }, .{ 2, "4.25", 0 }, .{ null, "2014.75", 1 } };
    for (expected, rows) |e, r| {
        try expectEqual(e[0], r.user_id);
        try expect(r.total.?.eql(try fixture.Amount.parse(e[1])));
        try expectEqual(e[2], r.is_total);
    }
}

// suite.ts:2440 cubes every combination of the keys
test "CUBE：键的每种组合都汇总" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(fixture.Post).groupBy(.{ p.user_id, p.title }).cube().select(struct { user_id: ?i64, title: ?[]const u8, n: i64 }, .{
        .user_id = p.user_id,
        .title = p.title,
        .n = chain.count(),
    }).toList(env.db, env.arena());
    // 4 个明细 + 2 个用户小计 + 4 个标题小计 + 1 个总计
    try expectEqual(11, rows.len);
    const total = for (rows) |r| {
        if (r.user_id == null and r.title == null) break r.n;
    } else 0;
    try expectEqual(4, total);
}
