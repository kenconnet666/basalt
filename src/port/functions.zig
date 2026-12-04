//! 移植自 easy-query-ts `packages/test/src/suite.ts` 的 functions and CASE 组和 function library 组（提交 817d60b）。
//! JSON 函数在 P5。groupJoin 上的 joining 顺序是导航上的 orderBy（原版写在 joining 的选项里）。
//! 和原版的不同：可选参数拆成两个方法（`substring(0, 3)` / `substringFrom(4)`）或写全（`padStart(3, " ")`）；
//! cast 按目标类型分成 castText / castFloat / castDecimal；CASE 是 `chain.caseWhen(.{ .{ 条件, 值 }, … }, 否则)`，没有 ELSE 写 null；
//! 文字模板是 `chain.text("…{}…", .{ … })`；窗口函数是 `chain.firstValue(x).over(分区, 排序).rows(…)`。
//! 时刻的年月日、格式化按 UTC 算。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Amount = fixture.Amount;
const u = refs.user;
const p = refs.post;

fn alice() @TypeOf(chain.from(fixture.User).where(.{u.name.eq("alice")})) {
    return chain.from(fixture.User).where(.{u.name.eq("alice")});
}

fn approx(expected: f64, actual: ?f64) !void {
    try std.testing.expectApproxEqAbs(expected, actual.?, 1e-9);
}

// suite.ts:936 runs string functions
test "字符串函数：截取、替换、查找、左右取" {
    var env = try fixture.seeded();
    defer env.deinit();
    const row = try chain.from(fixture.Post).where(.{p.id.eq(1)}).select(struct {
        head: []const u8,
        tail: []const u8,
        replaced: []const u8,
        found: i32,
        missing: i32,
        left: []const u8,
        right: []const u8,
        right_all: []const u8,
    }, .{
        .head = p.title.substring(0, 3),
        .tail = p.title.substringFrom(4),
        .replaced = p.title.replace("orm", "ORM"),
        .found = p.title.indexOf("tips"),
        .missing = p.title.indexOf("zzz"),
        .left = p.title.left(3),
        .right = p.title.right(4),
        .right_all = p.title.right(100),
    }).single(env.db, env.arena());
    try expectEqualStrings("orm", row.head);
    try expectEqualStrings("tips", row.tail);
    try expectEqualStrings("ORM tips", row.replaced);
    try expectEqual(4, row.found);
    try expectEqual(-1, row.missing);
    try expectEqualStrings("orm", row.left);
    try expectEqualStrings("tips", row.right);
    try expectEqualStrings("orm tips", row.right_all);
}

// suite.ts:965 runs math functions
test "数学函数：舍入、取整、绝对值、余数" {
    var env = try fixture.seeded();
    defer env.deinit();
    const post = try chain.from(fixture.Post).where(.{p.id.eq(3)}).select(struct { rounded: Amount, floor: Amount, ceil: Amount, abs: Amount }, .{
        .rounded = p.amount.round(1),
        .floor = p.amount.floor(),
        .ceil = p.amount.ceil(),
        .abs = p.amount.minus(5).abs(),
    }).single(env.db, env.arena());
    try expect(post.rounded.eql(try Amount.parse("1.3")));
    try expect(post.floor.eql(Amount.fromInt(1)));
    try expect(post.ceil.eql(Amount.fromInt(2)));
    try expect(post.abs.eql(try Amount.parse("3.75")));
    const user = try alice().select(struct { mod: ?i32, diff: ?i32 }, .{ .mod = u.age.mod(7), .diff = u.age.minus(40).abs() }).single(env.db, env.arena());
    try expectEqual(2, user.mod);
    try expectEqual(10, user.diff);
}

// suite.ts:990 adds days and months and diffs dates
test "日期加天数、月数，相差的天数" {
    var env = try fixture.seeded();
    defer env.deinit();
    // created_at = 2026-01-02T03:04:05.006Z
    const row = try alice().select(struct { plus30: i32, plus30_day: i32, minus2: i32, plus11m: i32, plus12m: i32, diff: i32 }, .{
        .plus30 = u.created_at.addDays(30).month(),
        .plus30_day = u.created_at.addDays(30).day(),
        .minus2 = u.created_at.addDays(-2).year(),
        .plus11m = u.created_at.addMonths(11).month(),
        .plus12m = u.created_at.addMonths(12).year(),
        .diff = u.created_at.diffDays(try orm.DateTime.parse("2025-12-31T00:00:00Z")),
    }).single(env.db, env.arena());
    try expectEqual(2, row.plus30);
    try expectEqual(1, row.plus30_day);
    try expectEqual(2025, row.minus2);
    try expectEqual(12, row.plus11m);
    try expectEqual(2027, row.plus12m);
    try expectEqual(2, row.diff);
}

// suite.ts:1015 casts and nullIfs
test "类型转换和 NULLIF" {
    var env = try fixture.seeded();
    defer env.deinit();
    const row = try alice().select(struct { text: ?[]const u8, double: ?f64, decimal: ?orm.Decimal(10, 2), nulled: ?i32, kept: ?i32 }, .{
        .text = u.age.castText(),
        .double = u.age.castFloat(),
        .decimal = u.age.castDecimal(10, 2),
        .nulled = u.age.nullIf(30),
        .kept = u.age.nullIf(31),
    }).single(env.db, env.arena());
    try expectEqualStrings("30", row.text.?);
    try expectEqual(30, row.double);
    try expect(row.decimal.?.eql(orm.Decimal(10, 2).fromInt(30)));
    try expectEqual(null, row.nulled);
    try expectEqual(30, row.kept);
}

// suite.ts:1035 builds CASE WHEN with literal and expression branches
test "CASE WHEN：字面量和表达式的分支，没有 ELSE 时是 NULL" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { name: []const u8, group: []const u8, adult: i64, label: ?[]const u8 }, .{
        // bob 的年龄是 NULL，比较结果是 NULL，落到 ELSE
        .group = chain.caseWhen(.{ .{ u.age.lt(18), "minor" }, .{ u.age.lt(65), "adult" } }, "unknown"),
        .adult = chain.caseWhen(.{.{ u.age.ge(18), 1 }}, 0),
        .label = chain.caseWhen(.{.{ u.age.isNull(), u.name.upper() }}, null),
    }).toList(env.db, env.arena());
    const expected = [_]struct { []const u8, []const u8, i64, ?[]const u8 }{ .{ "alice", "adult", 1, null }, .{ "bob", "unknown", 0, "BOB" }, .{ "carol", "minor", 0, null } };
    for (expected, rows) |e, r| {
        try expectEqualStrings(e[0], r.name);
        try expectEqualStrings(e[1], r.group);
        try expectEqual(e[2], r.adult);
        if (e[3]) |l| try expectEqualStrings(l, r.label.?) else try expectEqual(null, r.label);
    }
}

// suite.ts:1055 uses CASE inside conditions and aggregates
test "CASE 当条件、当聚合的参数" {
    var env = try fixture.seeded();
    defer env.deinit();
    const names = try chain.from(fixture.User).where(.{chain.caseWhen(.{.{ u.age.ge(18), "adult" }}, "minor").eq("adult")}).select(struct { name: []const u8 }, .{}).toList(env.db, env.arena());
    try expectEqual(1, names.len);
    try expectEqualStrings("alice", names[0].name);
    // 金额大于 5 的帖子数（10.50 与 2000.00 两篇）
    try expectEqual(2, try chain.from(fixture.Post).sum(env.db, env.arena(), chain.caseWhen(.{.{ p.amount.gt("5"), 1 }}, 0)));
}

// suite.ts:3456 string functions: pad, trim, compare, notStartsWith, text template
test "字符串函数：补足、去空白、比大小、不以…开头、文字模板" {
    var env = try fixture.seeded();
    defer env.deinit();
    const row = try alice().select(struct { left: []const u8, right: []const u8, cut: []const u8, trimmed: []const u8, compare: i32, same: i32, label: []const u8 }, .{
        .left = u.name.padStart(7, "*"),
        .right = u.name.padEnd(7, "-"),
        .cut = u.name.padStart(3, " "),
        .trimmed = chain.text("  {}  ", .{u.name}).ltrim().rtrim(),
        .compare = u.name.compare("bob"),
        .same = u.name.compare("alice"),
        .label = chain.text("用户 {}，{} 岁", .{ u.name, u.age }),
    }).single(env.db, env.arena());
    try expectEqualStrings("**alice", row.left);
    try expectEqualStrings("alice--", row.right);
    try expectEqualStrings("ali", row.cut);
    try expectEqualStrings("alice", row.trimmed);
    try expectEqual(-1, row.compare);
    try expectEqual(0, row.same);
    try expectEqualStrings("用户 alice，30 岁", row.label);
    const names = try chain.from(fixture.User).where(.{ u.name.notStartsWith("a"), u.name.notEndsWith("ol") }).select(struct { name: []const u8 }, .{}).toList(env.db, env.arena());
    try expectEqual(1, names.len);
    try expectEqualStrings("bob", names[0].name);
}

// suite.ts:3488 math functions
test "数学函数：符号、截断、乘方、开方、对数、atan2" {
    var env = try fixture.seeded();
    defer env.deinit();
    const row = try chain.from(fixture.Post).where(.{p.title.eq("orm tips")}).select(struct { sign: Amount, truncated: Amount, power: f64, sqrt: f64, ln: f64, log10: f64, log2: f64, atan2: f64 }, .{
        .sign = p.amount.minus("20").sign(),
        .truncated = p.amount.truncate(0),
        .power = p.amount.power(2),
        .sqrt = p.amount.times(4).sqrt(),
        .ln = p.amount.ln(),
        .log10 = p.amount.times(10).log10(),
        .log2 = p.amount.minus("2.5").log(2),
        .atan2 = p.amount.atan2(p.amount),
    }).single(env.db, env.arena());
    try expect(row.sign.eql(Amount.fromInt(-1)));
    try expect(row.truncated.eql(Amount.fromInt(10)));
    try approx(110.25, row.power);
    try approx(@sqrt(42.0), row.sqrt);
    try approx(@log(10.5), row.ln);
    try approx(std.math.log10(105.0), row.log10);
    try approx(3, row.log2);
    try approx(std.math.pi / 4.0, row.atan2);
}

// suite.ts:3514 date functions: parts, format, add, diff, now
test "日期函数：部分、格式化、加减、相差、当前时刻" {
    var env = try fixture.seeded();
    defer env.deinit();
    const arena = env.arena();
    // 2026-01-02T03:04:05.006Z 是星期五
    const row = try alice().select(struct {
        hour: i32,
        minute: i32,
        second: i32,
        day_of_year: i32,
        day_of_week: i32,
        iso: i32,
        text: []const u8,
        later: orm.DateTime,
        next_year: orm.DateTime,
        by_column: orm.DateTime,
        hours: i64,
        minutes: i64,
    }, .{
        .hour = u.created_at.hour(),
        .minute = u.created_at.minute(),
        .second = u.created_at.second(),
        .day_of_year = u.created_at.dayOfYear(),
        .day_of_week = u.created_at.dayOfWeek(),
        .iso = u.created_at.isoDayOfWeek(),
        .text = u.created_at.format("yyyy/MM/dd HH:mm:ss 写入"),
        .later = u.created_at.addHours(2),
        .next_year = u.created_at.addYears(1),
        .by_column = u.created_at.add(u.age, .day),
        .hours = u.created_at.addHours(5).addMinutes(30).diff(u.created_at, .hour),
        .minutes = u.created_at.diff(u.created_at.addMinutes(90), .minute),
    }).single(env.db, arena);
    try expectEqual(3, row.hour);
    try expectEqual(4, row.minute);
    try expectEqual(5, row.second);
    try expectEqual(2, row.day_of_year);
    try expectEqual(5, row.day_of_week);
    try expectEqual(5, row.iso);
    try expectEqualStrings("2026/01/02 03:04:05 写入", row.text);
    try expectEqualStrings("2026-01-02T05:04:05.006Z", try arena.print("{f}", .{row.later}));
    try expectEqualStrings("2027-01-02T03:04:05.006Z", try arena.print("{f}", .{row.next_year}));
    try expectEqualStrings("2026-02-01T03:04:05.006Z", try arena.print("{f}", .{row.by_column}));
    try expectEqual(5, row.hours);
    try expectEqual(-90, row.minutes);
    try expectEqual(3, try chain.from(fixture.User).where(.{chain.now().gt(u.created_at)}).count(env.db, arena));
}

// suite.ts:3566 greatest / least ignore NULL
test "greatest / least 忽略 NULL" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { hi: i32, lo: i32 }, .{ .hi = chain.greatest(.{ u.age, 20 }), .lo = chain.least(.{ u.age, 20 }) }).toList(env.db, env.arena());
    for ([_][2]i32{ .{ 30, 20 }, .{ 20, 20 }, .{ 20, 17 } }, rows) |e, r| {
        try expectEqual(e[0], r.hi);
        try expectEqual(e[1], r.lo);
    }
}

// suite.ts:3580 joining: in groups, on navigations and on group joins
test "joining：分组里、导航上拼成一串，按指定顺序" {
    var env = try fixture.seeded();
    defer env.deinit();
    const grouped = try chain.from(fixture.Post).groupBy(.{p.user_id}).orderBy(.{p.user_id}).select(struct { user_id: i64, titles: ?[]const u8 }, .{
        .user_id = p.user_id,
        .titles = p.title.joining("|").orderBy(.{p.id}),
    }).toList(env.db, env.arena());
    try expectEqualStrings("orm tips|sql 100%", grouped[0].titles.?);
    try expectEqualStrings("orm_v2|hello", grouped[1].titles.?);
    const up = u.posts().it;
    const users = try chain.from(fixture.User).orderBy(.{u.id}).select(struct { titles: ?[]const u8, grouped: ?[]const u8 }, .{
        .titles = u.posts().orderBy(.{up.id.desc()}).joining(up.title, "、"),
        .grouped = u.posts().orderBy(.{up.id}).groupJoin().joining(up.title, ","),
    }).toList(env.db, env.arena());
    try expectEqualStrings("sql 100%、orm tips", users[0].titles.?);
    try expectEqualStrings("orm tips,sql 100%", users[0].grouped.?);
    try expectEqualStrings("hello、orm_v2", users[1].titles.?);
    try expectEqualStrings("orm_v2,hello", users[1].grouped.?);
    try expectEqual(null, users[2].titles);
    try expectEqual(null, users[2].grouped);
}

// suite.ts:3643 window value functions: firstValue / lastValue / nthValue
test "窗口里的第一行、最后一行、第 n 行" {
    var env = try fixture.seeded();
    defer env.deinit();
    const rows = try chain.from(fixture.Post).orderBy(.{p.id}).select(struct { first: []const u8, last: []const u8, second: ?[]const u8 }, .{
        .first = chain.firstValue(p.title).over(.{p.user_id}, .{p.id}),
        .last = chain.lastValue(p.title).over(.{p.user_id}, .{p.id}).rows(.unbounded_preceding, .unbounded_following),
        .second = chain.nthValue(p.title, 2).over(.{p.user_id}, .{p.id}).rows(.unbounded_preceding, .unbounded_following),
    }).toList(env.db, env.arena());
    try expectEqualStrings("orm tips", rows[0].first);
    try expectEqualStrings("sql 100%", rows[0].last);
    try expectEqualStrings("orm_v2", rows[3].first);
    try expectEqualStrings("hello", rows[3].last);
    for ([_][]const u8{ "sql 100%", "sql 100%", "hello", "hello" }, rows) |e, r| try expectEqualStrings(e, r.second.?);
}
