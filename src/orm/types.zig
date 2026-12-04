//! 列类型：库里的时间、日期、定点小数，和 JSON 列、枚举列的编解码。
//!
//! 列类型的约定（自己定的，见 docs/tests.md 第 2 节）：类型自己声明和驱动之间怎么传，内置的几种也走这条路：
//! - `pub fn toSql(self, arena) !orm.Value`、`pub fn fromSql(v: orm.Value, arena) !T`
//! - `pub const column_type = .{ .postgres = "…", .mysql = "…" }`：建表用
//! - 可选 `pub fn acceptsOperand(comptime V: type) bool`：条件里能和哪些类型的值比（默认只有它自己）
//! - 可选 `pub const numeric = true`：生成的引用上是数字列（sum 的结果是它自己，avg 是 f64）；
//!   `pub const temporal = true`：是时间列（比较、区间、max / min）
//!
//! 没有 toSql 的结构体、切片（`[]const u8` 除外）、数组字段是 JSON 列：用 typed.zig 按类型严格编解码，PG 存成 jsonb。
//! enum 字段存成标签名的文字，读到不认识的值是 error.InvalidEnum。

const std = @import("std");
const orm = @import("orm.zig");
const typed = @import("../typed.zig");
const jsonc = @import("../jsonc.zig");

const Allocator = std.mem.Allocator;
const Value = orm.Value;

// ───────── 时间和日期 ─────────

/// 时刻：UTC 的微秒数（1970-01-01T00:00:00Z 起）。PG 是 `timestamptz`，驱动里也是这个微秒数，不经过文字。
/// JSON 里写成 ISO 8601 的文字（`2026-01-02T03:04:05.006Z`）。
pub const DateTime = struct {
    us: i64,

    /// 生成的引用上是时间列（比较、区间、max / min）
    pub const temporal = true;
    pub const column_type = .{ .postgres = "timestamptz", .mysql = "datetime(6)" };

    pub fn fromUnixMillis(ms: i64) DateTime {
        return .{ .us = ms * std.time.us_per_ms };
    }

    pub fn unixMillis(t: DateTime) i64 {
        return @divFloor(t.us, std.time.us_per_ms);
    }

    /// `2026-01-02T03:04:05.006Z`：日期和时间之间是 T 或空格，秒的小数最多 6 位，时区写 Z、±HH:MM 或 ±HH（没写当 UTC）；
    /// 只有日期时是当天 0 点
    pub fn parse(text: []const u8) error{InvalidDateTime}!DateTime {
        const day = (Date.parse(text[0..@min(text.len, 10)]) catch return error.InvalidDateTime).days;
        var us: i64 = @as(i64, day) * std.time.us_per_day;
        if (text.len == 10) return .{ .us = us };
        if (text.len < 19 or (text[10] != 'T' and text[10] != ' ') or text[13] != ':' or text[16] != ':') return error.InvalidDateTime;
        const h = digits(text[11..13]) orelse return error.InvalidDateTime;
        const m = digits(text[14..16]) orelse return error.InvalidDateTime;
        const s = digits(text[17..19]) orelse return error.InvalidDateTime;
        if (h > 23 or m > 59 or s > 60) return error.InvalidDateTime;
        us += (h * 3600 + m * 60 + s) * std.time.us_per_s;
        var at: usize = 19;
        if (at < text.len and text[at] == '.') {
            at += 1;
            var scale: i64 = 100_000;
            const begin = at;
            while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) {
                if (at - begin < 6) us += @as(i64, text[at] - '0') * scale;
                scale = @divTrunc(scale, 10);
            }
            if (at == begin) return error.InvalidDateTime;
        }
        const zone = text[at..];
        if (zone.len == 0 or std.mem.eql(u8, zone, "Z") or std.mem.eql(u8, zone, "z")) return .{ .us = us };
        if (zone[0] != '+' and zone[0] != '-') return error.InvalidDateTime;
        const zh = digits(zone[1..@min(zone.len, 3)]) orelse return error.InvalidDateTime;
        const zm: i64 = switch (zone.len) {
            3 => 0,
            6 => if (zone[3] == ':') digits(zone[4..6]) orelse return error.InvalidDateTime else return error.InvalidDateTime,
            5 => digits(zone[3..5]) orelse return error.InvalidDateTime,
            else => return error.InvalidDateTime,
        };
        const offset = (zh * 60 + zm) * std.time.us_per_min;
        return .{ .us = if (zone[0] == '+') us - offset else us + offset };
    }

    /// ISO 8601 的 UTC 时刻：微秒是 1000 的倍数时写 3 位小数，否则 6 位（`{f}`）
    pub fn format(t: DateTime, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const day = @divFloor(t.us, std.time.us_per_day);
        const rest = t.us - day * std.time.us_per_day;
        try (Date{ .days = @intCast(day) }).format(w);
        const secs = @divFloor(rest, std.time.us_per_s);
        const frac = rest - secs * std.time.us_per_s;
        try w.print("T{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(@divFloor(secs, 3600))), @as(u64, @intCast(@mod(@divFloor(secs, 60), 60))), @as(u64, @intCast(@mod(secs, 60))) });
        if (@mod(frac, 1000) == 0) try w.print(".{d:0>3}Z", .{@as(u64, @intCast(@divFloor(frac, 1000)))}) else try w.print(".{d:0>6}Z", .{@as(u64, @intCast(frac))});
    }

    pub fn toSql(t: DateTime, _: Allocator) !Value {
        return .{ .int = t.us };
    }

    pub fn fromSql(v: Value, _: Allocator) !DateTime {
        return switch (v) {
            .int => |us| .{ .us = us },
            .text => |s| parse(s),
            else => error.TypeMismatch,
        };
    }

    pub fn jsoncEncode(t: DateTime, e: *typed.Encoder) typed.Encoder.Error!void {
        try e.s.print("\"{f}\"", .{t});
    }

    pub fn jsoncDecode(d: *typed.Decoder, v: jsonc.Value) typed.DecodeError!DateTime {
        if (v.data != .string) return d.fail(v, "expected an ISO 8601 date-time string", .{});
        return parse(v.data.string) catch d.fail(v, "'{s}' is not an ISO 8601 date-time", .{v.data.string});
    }
};

/// 日期：1970-01-01 起的天数。PG 是 `date`；JSON 和参数里写成 `2026-01-02`。
pub const Date = struct {
    days: i32,

    pub const temporal = true;
    pub const column_type = .{ .postgres = "date", .mysql = "date" };

    pub fn fromCivil(year: i32, month: u8, day: u8) Date {
        return .{ .days = @intCast(daysFromCivil(year, month, day)) };
    }

    /// `YYYY-MM-DD`
    pub fn parse(text: []const u8) error{InvalidDate}!Date {
        if (text.len != 10 or text[4] != '-' or text[7] != '-') return error.InvalidDate;
        const y = digits(text[0..4]) orelse return error.InvalidDate;
        const m = digits(text[5..7]) orelse return error.InvalidDate;
        const d = digits(text[8..10]) orelse return error.InvalidDate;
        if (m < 1 or m > 12 or d < 1 or d > daysInMonth(y, @intCast(m))) return error.InvalidDate;
        return fromCivil(@intCast(y), @intCast(m), @intCast(d));
    }

    pub fn format(d: Date, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const c = civilFromDays(d.days);
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(c.y)), c.m, c.d });
    }

    /// PG 按文字接（驱动没有二进制的 date 编码）
    pub fn toSql(d: Date, arena: Allocator) !Value {
        return .{ .text = try arena.print("{f}", .{d}) };
    }

    pub fn fromSql(v: Value, _: Allocator) !Date {
        return switch (v) {
            .int => |n| .{ .days = std.math.cast(i32, n) orelse return error.TypeMismatch },
            .text => |s| parse(s[0..@min(s.len, 10)]),
            else => error.TypeMismatch,
        };
    }

    pub fn jsoncEncode(d: Date, e: *typed.Encoder) typed.Encoder.Error!void {
        try e.s.print("\"{f}\"", .{d});
    }

    pub fn jsoncDecode(dec: *typed.Decoder, v: jsonc.Value) typed.DecodeError!Date {
        if (v.data != .string) return dec.fail(v, "expected a YYYY-MM-DD string", .{});
        return parse(v.data.string) catch dec.fail(v, "'{s}' is not a YYYY-MM-DD date", .{v.data.string});
    }
};

fn digits(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var n: i64 = 0;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        n = n * 10 + (ch - '0');
    }
    return n;
}

fn isLeap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

fn daysInMonth(y: i64, m: u8) i64 {
    return switch (m) {
        2 => if (isLeap(y)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// 公历日期 → 1970-01-01 起的天数（Howard Hinnant 的 days_from_civil）
fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, month) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(days: i64) struct { y: i64, m: u8, d: u8 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @intFromBool(m <= 2), .m = @intCast(m), .d = @intCast(d) };
}

// ───────── 定点小数 ─────────

/// 定点小数：值乘 10^scale 存成 i128，精确运算。PG 是 `numeric(precision, scale)`，和驱动之间用文字传（不丢精度）；
/// JSON 里写成文字 `"10.50"`（JS 的 number 装不下大金额）。条件里可以和整数、浮点数、数字文字比（`p.amount.gt("100")`）
pub fn Decimal(comptime precision: u8, comptime scale: u8) type {
    if (scale > precision or precision > 38) @compileError("Decimal(precision, scale) needs scale <= precision <= 38");
    return struct {
        units: i128,

        const Self = @This();
        pub const numeric = true;
        pub const column_type = .{
            .postgres = std.fmt.comptimePrint("numeric({d}, {d})", .{ precision, scale }),
            .mysql = std.fmt.comptimePrint("decimal({d}, {d})", .{ precision, scale }),
        };
        /// 10^scale
        pub const factor: i128 = std.math.powi(i128, 10, scale) catch unreachable;

        pub fn fromInt(n: i64) Self {
            return .{ .units = @as(i128, n) * factor };
        }

        /// `-12.5`、`3`、`0.125`：小数位多于 scale 时四舍五入（离零远的方向）
        pub fn parse(text: []const u8) error{InvalidDecimal}!Self {
            var s = std.mem.trim(u8, text, " ");
            const neg = s.len > 0 and s[0] == '-';
            if (s.len > 0 and (s[0] == '-' or s[0] == '+')) s = s[1..];
            const dot = std.mem.findScalar(u8, s, '.');
            const int_part = s[0 .. dot orelse s.len];
            const frac_part = if (dot) |d| s[d + 1 ..] else "";
            if (int_part.len == 0 and frac_part.len == 0) return error.InvalidDecimal;
            var units: i128 = 0;
            for (int_part) |ch| {
                if (!std.ascii.isDigit(ch)) return error.InvalidDecimal;
                units = std.math.add(i128, std.math.mul(i128, units, 10) catch return error.InvalidDecimal, ch - '0') catch return error.InvalidDecimal;
            }
            units = std.math.mul(i128, units, factor) catch return error.InvalidDecimal;
            var place: i128 = factor;
            for (frac_part, 0..) |ch, i| {
                if (!std.ascii.isDigit(ch)) return error.InvalidDecimal;
                if (i < scale) {
                    place = @divExact(place, 10);
                    units += @as(i128, ch - '0') * place;
                } else if (i == scale and ch >= '5') {
                    units += 1;
                }
            }
            return .{ .units = if (neg) -units else units };
        }

        /// 固定 scale 位小数：`2010.50`
        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const abs: u128 = @abs(self.units);
            if (self.units < 0) try w.writeByte('-');
            try w.print("{d}", .{abs / @as(u128, @intCast(factor))});
            if (scale > 0) try w.print(comptime std.fmt.comptimePrint(".{{d:0>{d}}}", .{scale}), .{abs % @as(u128, @intCast(factor))});
        }

        pub fn toFloat(self: Self) f64 {
            return @as(f64, @floatFromInt(self.units)) / @as(f64, @floatFromInt(factor));
        }

        pub fn eql(a: Self, b: Self) bool {
            return a.units == b.units;
        }

        pub fn toSql(self: Self, arena: Allocator) !Value {
            return .{ .text = try arena.print("{f}", .{self}) };
        }

        pub fn fromSql(v: Value, _: Allocator) !Self {
            return switch (v) {
                .text => |s| parse(s),
                .int => |n| fromInt(n),
                .float => |f| .{ .units = @intFromFloat(@round(f * @as(f64, @floatFromInt(factor)))) },
                else => error.TypeMismatch,
            };
        }

        pub fn acceptsOperand(comptime V: type) bool {
            return V == Self or V == comptime_int or V == comptime_float or orm.isString(V) or switch (@typeInfo(V)) {
                .int, .float => true,
                else => false,
            };
        }

        pub fn jsoncEncode(self: Self, e: *typed.Encoder) typed.Encoder.Error!void {
            try e.s.print("\"{f}\"", .{self});
        }

        pub fn jsoncDecode(d: *typed.Decoder, v: jsonc.Value) typed.DecodeError!Self {
            return switch (v.data) {
                .string => |s| parse(s) catch d.fail(v, "'{s}' is not a decimal number", .{s}),
                .number => |s| parse(s) catch d.fail(v, "'{s}' does not fit Decimal({d}, {d})", .{ s, precision, scale }),
                else => d.fail(v, "expected a decimal number", .{}),
            };
        }
    };
}

// ───────── 按类型编解码（前端和驱动之间） ─────────

/// 类型自己声明了和驱动之间怎么传（toSql / fromSql）
pub fn isCustom(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "toSql") and @hasDecl(T, "fromSql"),
        else => false,
    };
}

/// 存成 JSON 的列：结构体 / 联合、切片（字符串除外）、数组，而且没有自己的 toSql
pub fn isJson(comptime T: type) bool {
    if (isCustom(T) or orm.isString(T) or T == Value) return false;
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .array => true,
        .pointer => |p| p.size == .slice,
        else => false,
    };
}

/// 一个 Zig 值 → 传给驱动的 Value：类型自己的 toSql、JSON（文字）、其余同 orm.toValue
pub fn encode(arena: Allocator, v: anytype) !Value {
    const T = @TypeOf(v);
    if (@typeInfo(T) == .optional) return if (v) |x| encode(arena, x) else .null;
    if (comptime isCustom(T)) return v.toSql(arena);
    if (comptime isJson(T) and T != []const Value and T != []Value) {
        var out: std.Io.Writer.Allocating = .init(arena);
        typed.encode(&out.writer, v, .{ .indent = 0 }) catch return error.OutOfMemory;
        return .{ .text = out.written() };
    }
    return orm.toValue(v);
}

/// 驱动给的 Value → 结果里的一个字段。数字列也接受文字（PG 的 numeric 按文字给，如 SUM(bigint)、AVG）
pub fn decode(comptime T: type, arena: Allocator, v: Value) !T {
    if (@typeInfo(T) == .optional) return if (v == .null) null else try decode(@typeInfo(T).optional.child, arena, v);
    if (comptime isCustom(T)) return T.fromSql(v, arena);
    if (comptime isJson(T)) {
        if (v != .text) return error.TypeMismatch;
        var diag: jsonc.Diagnostic = .{};
        return typed.parseAs(T, arena, v.text, &diag) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
    }
    return switch (@typeInfo(T)) {
        .int => switch (v) {
            .int => |n| std.math.cast(T, n) orelse error.TypeMismatch,
            .text => |s| std.fmt.parseInt(T, s, 10) catch error.TypeMismatch,
            else => error.TypeMismatch,
        },
        .float => switch (v) {
            .float => |f| @floatCast(f),
            .int => |n| @floatFromInt(n),
            .text => |s| std.fmt.parseFloat(T, s) catch error.TypeMismatch,
            else => error.TypeMismatch,
        },
        .bool => if (v == .boolean) v.boolean else error.TypeMismatch,
        .@"enum" => if (v == .text) std.meta.stringToEnum(T, v.text) orelse error.InvalidEnum else error.TypeMismatch,
        else => if (T == []const u8 and v == .text) v.text else error.TypeMismatch,
    };
}

/// 建表时的列类型（dialect 是 sql.Dialect 的标签名）
pub fn columnType(comptime T: type, comptime dialect: []const u8) []const u8 {
    if (comptime isCustom(T)) return @field(T.column_type, dialect);
    if (comptime isJson(T)) return if (std.mem.eql(u8, dialect, "mysql")) "json" else "jsonb";
    const mysql = comptime std.mem.eql(u8, dialect, "mysql");
    return switch (@typeInfo(T)) {
        .int => |x| if (x.bits <= 16) "smallint" else if (x.bits <= 32) "integer" else "bigint",
        .float => |x| if (x.bits <= 32) "real" else "double precision",
        .bool => "boolean",
        // MySQL 的 text 不能直接进唯一索引
        .@"enum" => if (mysql) "varchar(255)" else "text",
        else => if (orm.isString(T)) (if (mysql) "varchar(255)" else "text") else @compileError("no column type for " ++ @typeName(T)),
    };
}

// ───────── 测试 ─────────

test "列类型：时刻、日期的文字和微秒数互转，时区换算成 UTC" {
    const t = try DateTime.parse("2026-01-02T03:04:05.006Z");
    try std.testing.expectEqual(@as(i64, 1767323045006000), t.us);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("2026-01-02T03:04:05.006Z", try std.mem.print(&buf, "{f}", .{t}));
    try std.testing.expectEqual(t, try DateTime.parse("2026-01-02 11:04:05.006+08:00"));
    try std.testing.expectEqualStrings("1969-12-31T23:59:59.999999Z", try std.mem.print(&buf, "{f}", .{DateTime{ .us = -1 }}));
    try std.testing.expectError(error.InvalidDateTime, DateTime.parse("2026-02-30T00:00:00Z"));
    try std.testing.expectEqual(@as(i32, 0), (try Date.parse("1970-01-01")).days);
    try std.testing.expectEqual(@as(i32, 11016), (try Date.parse("2000-02-29")).days);
    try std.testing.expectEqualStrings("1899-12-31", try std.mem.print(&buf, "{f}", .{Date{ .days = -25568 }}));
}

test "列类型：定点小数的解析、四舍五入、写成固定位数；JSON 列、枚举列的编解码" {
    const D = Decimal(12, 2);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(i128, 1050), (try D.parse("10.5")).units);
    try std.testing.expectEqual(@as(i128, -13), (try D.parse("-0.125")).units);
    try std.testing.expectEqualStrings("-0.05", try std.mem.print(&buf, "{f}", .{D{ .units = -5 }}));
    try std.testing.expectEqualStrings("2010.50", try std.mem.print(&buf, "{f}", .{try D.fromSql(.{ .text = "2010.5" }, undefined)}));
    try std.testing.expectError(error.InvalidDecimal, D.parse("1e3"));

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Attrs = struct { tags: []const []const u8 };
    const v = try encode(arena, Attrs{ .tags = &.{"vip"} });
    try std.testing.expectEqualStrings("{\"tags\":[\"vip\"]}", v.text);
    try std.testing.expectEqualStrings("vip", (try decode(Attrs, arena, v)).tags[0]);
    try std.testing.expectError(error.InvalidJson, decode(Attrs, arena, .{ .text = "{\"tag\":1}" }));
    const Status = enum { draft, published };
    try std.testing.expectEqual(Status.published, try decode(Status, arena, .{ .text = "published" }));
    try std.testing.expectError(error.InvalidEnum, decode(Status, arena, .{ .text = "gone" }));
    try std.testing.expectEqual(@as(?f64, 2.5), try decode(?f64, arena, .{ .text = "2.5000" }));
}
