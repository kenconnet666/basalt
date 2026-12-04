//! 查询 DSL：链式调用 + 代码生成的表引用，贴近 easy-query-ts。
//!
//!     const u = refs.user;                                   // refgen.zig 按实体生成的引用
//!     const p = u.posts().it;                                // 一对多的元素：代替 easy-query-ts 里的 p => …
//!     const rows = try chain.from(User)
//!         .where(.{
//!             u.name.like("ts%"),
//!             if (form.min_age) |a| u.age.ge(a) else null,  // null 就不加这一条：代替 cond && expr
//!             u.company().city.eq("Hangzhou"),              // 多对一：隐式 LEFT JOIN
//!             u.posts().any(.{p.score.gt(10)}),              // 一对多：EXISTS
//!             chain.or_(.{ u.age.isNull(), u.age.lt(18) }),
//!         })
//!         .orderBy(.{ u.created_at.desc(), u.id })
//!         .select(UserCard, .{                               // 结果类型自己声明，同名列不用写
//!             .company = u.company().name,
//!             .post_count = u.posts().count(),
//!             .posts = u.posts().orderBy(.{p.score.desc()}).toList(.{}),  // 第二条查询，拼成对象树
//!         })
//!         .toList(db, arena);
//!
//!     chain.update(User).set(.{ .age = u.age.plus(1) }).where(.{u.id.eq(id)})
//!
//! 引用是生成的普通泛型结构体（refs.zig）：列是零大小的字段（Col），多对一是返回下一层引用的方法，
//! 一对多是返回 ManyQ 的方法（any / count / where / orderBy / toList，元素是 `it`）。引用的路径在类型里，
//! 条件的结构编译期已知，降到 orm.zig 的 IR，由 sql.zig（这里 import 成 planner）在编译期规划成模板（方言取自执行器的类型）。
//! 方法的返回类型用到才分析：层数不限，ZLS 能补全。

const std = @import("std");
const orm = @import("orm.zig");
const planner = @import("sql.zig");
const dynamic = @import("dynamic.zig");

// ───────── 列和表达式 ─────────
//
// 操作数分三类，各有自己的方法集，补全里只出现合适的：文本 Text（LIKE、字符串函数）、数字 Num（算术、聚合）、
// 其他 Basic（布尔、枚举：只有比较）。列的类别由代码生成选好（refgen.zig 写 TextCol / NumCol / Col），不在编译期分支：
// ZLS 算不了 `if` 选出来的类型（docs/parity.md 第 15 节）。每类包着一个「来源」S（列、函数、算术），
// S 给出 ColType（值的类型）、what（报错里的名字）和 operand（降成 IR）。

/// 一列（来源）。nullable：路径上有可空的外键，取出来的值可能是 NULL（T 和它分开传：ZLS 显示得出 T）。
pub fn ColSrc(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return struct {
        pub const ColType = if (nullable) orm.Nullable(T) else T;
        pub const what = (if (path.len == 0) "" else path ++ ".") ++ field;

        pub fn operand(comptime _: []const []const u8, comptime _: *orm.Lower) orm.Expr {
            return orm.col(scope, path, field);
        }
    };
}

/// 文本列
pub fn TextCol(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return Text(ColSrc(scope, path, field, T, nullable));
}

/// 数字列
pub fn NumCol(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return Num(ColSrc(scope, path, field, T, nullable));
}

/// 时间列（orm.DateTime、orm.Date 这类声明了 `temporal` 的列类型）
pub fn TimeCol(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return Time(ColSrc(scope, path, field, T, nullable));
}

/// 其他列（布尔、枚举、JSON……）
pub fn Col(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return Basic(ColSrc(scope, path, field, T, nullable));
}

/// SQL 函数（来源）：NAME(参数)，T 是结果类型。方言各有写法的函数以后按方言换名字。
pub fn Func(comptime name: []const u8, comptime A: type, comptime T: type) type {
    return struct {
        a: A,
        pub const ColType = T;
        pub const what = name ++ "(" ++ A.what ++ ")";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return .{ .func = .{ .name = name, .args = &[_]orm.Expr{A.operand(deeper(src, &.{"a"}), lw)} } };
        }
    };
}

/// 参数可空时结果也可空
fn Like(comptime Src: type, comptime T: type) type {
    return if (@typeInfo(Src) == .optional) ?T else T;
}

/// SQL 模板（来源）：`parts[0] a[0] parts[1] a[1] …`（见 orm.Expr.sql）。A 是参数的元组类型：操作数降成表达式，
/// 值是参数；T 是结果类型。函数库的方法都用它（按 PG 写）
pub fn SqlSrc(comptime parts: []const []const u8, comptime A: type, comptime T: type, comptime opts: SqlOpts) type {
    if (parts.len != @typeInfo(A).@"struct".field_names.len + 1) @compileError("SqlSrc: parts must be one more than the arguments");
    return struct {
        a: A,
        pub const ColType = T;
        pub const what = std.mem.trimEnd(u8, parts[0], "( ") ++ "(…)";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var args: []const orm.Expr = &.{};
            for (@typeInfo(A).@"struct".field_names) |i| {
                const F = @FieldType(A, i);
                const s = deeper(src, &.{ "a", i });
                args = args ++ &[_]orm.Expr{if (opts.typed) typedArg(F, s, lw) else if (isOperand(F)) F.operand(s, lw) else lw.param(s)};
            }
            return .{ .sql = .{ .parts = parts, .args = args, .kind = opts.kind } };
        }
    };
}

/// typed：值参数写明类型（见 typedArg）。参数是整数位置（LEFT、LPAD、make_interval …）的不要写：bigint 不会自动转成 integer
pub const SqlOpts = struct { kind: orm.SqlKind = .plain, typed: bool = false };

/// 模板的一个参数：操作数降成表达式；值是参数，并按 Zig 类型写明 PG 的类型
/// （CASE 的分支、COALESCE、AT TIME ZONE 这些地方 PG 推不出参数的类型，会当成 text）
fn typedArg(comptime F: type, comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
    if (isOperand(F)) return F.operand(src, lw);
    const t = comptime pgTypeOf(F) orelse return lw.param(src);
    return orm.sqlExpr(&.{ "CAST(", " AS " ++ t ++ ")" }, &.{lw.param(src)});
}

fn pgTypeOf(comptime V: type) ?[]const u8 {
    const U = orm.Unwrap(V);
    if (orm.isString(U)) return "text";
    if (orm.types.isCustom(U)) return U.column_type.postgres;
    return switch (@typeInfo(U)) {
        .int, .comptime_int => "bigint",
        .float, .comptime_float => "double precision",
        .bool => "boolean",
        else => null,
    };
}

/// SQL 里的文字常量：单引号里的单引号写两个（PG 的 standard_conforming_strings 下反斜杠就是它自己）
fn sqlString(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "'";
        for (s) |ch| out = out ++ (if (ch == '\'') "''" else &[_]u8{ch});
        return out ++ "'";
    }
}

/// 一对参数的元组类型（模板的 A）
fn Args2(comptime X: type, comptime Y: type) type {
    return struct { X, Norm(Y) };
}

fn Args3(comptime X: type, comptime Y: type, comptime Z: type) type {
    return struct { X, Norm(Y), Norm(Z) };
}

/// 日期部分、截断、加减的单位
pub const TimeUnit = enum { year, quarter, month, week, day, hour, minute, second };

/// make_interval 的参数名
fn intervalArg(comptime unit: TimeUnit) []const u8 {
    return switch (unit) {
        .year => "years",
        .quarter => @compileError("add: use .month with 3 per quarter"),
        .month => "months",
        .week => "weeks",
        .day => "days",
        .hour => "hours",
        .minute => "mins",
        .second => "secs",
    };
}

/// diff 的单位是多少秒
fn unitSeconds(comptime unit: TimeUnit) []const u8 {
    return switch (unit) {
        .week => "604800",
        .day => "86400",
        .hour => "3600",
        .minute => "60",
        .second => "1",
        else => @compileError("diff: years, quarters and months have no fixed length; use .day or smaller"),
    };
}

/// 格式串（`yyyy/MM/dd HH:mm:ss`，同 Java / easy-query-ts）→ PG to_char 的模式：认得的字段换成 PG 的，其余文字放进双引号
/// （不认 AM/PM 的 `a`：普通文字里的 a 会被误换）
fn toCharPattern(comptime f: []const u8) []const u8 {
    comptime {
        const map = [_][2][]const u8{
            .{ "yyyy", "YYYY" }, .{ "yy", "YY" },   .{ "MM", "MM" }, .{ "dd", "DD" },   .{ "HH", "HH24" },
            .{ "hh", "HH12" },   .{ "mm", "MI" },   .{ "ss", "SS" }, .{ "SSS", "MS" },
        };
        var out: []const u8 = "";
        var literal: []const u8 = "";
        var i: usize = 0;
        outer: while (i < f.len) {
            for (map) |m| if (std.mem.startsWith(u8, f[i..], m[0])) {
                if (literal.len > 0) out = out ++ "\"" ++ literal ++ "\"";
                literal = "";
                out = out ++ m[1];
                i += m[0].len;
                continue :outer;
            };
            if (f[i] == '"' or f[i] == '\'') @compileError("format: quotes are not supported in the pattern");
            literal = literal ++ f[i .. i + 1];
            i += 1;
        }
        if (literal.len > 0) out = out ++ "\"" ++ literal ++ "\"";
        return out;
    }
}

/// round / floor / ceil / sign / truncate 的结果：小数列还是它自己，其余是 f64（PG 对整数做这些得先转成 numeric）
fn RoundType(comptime T: type) type {
    return Like(T, if (isNumericType(orm.Unwrap(T))) orm.Unwrap(T) else f64);
}

// Text / Num / Basic / Agg 的比较、IN、空值、排序方法各写一份，不用「声明 = 函数」的别名共用：
// ZLS 0.17.0 在链式表达式的结果上（`u.age.plus(1).`）会丢掉第一个别名的补全（别名写成 `Ops(Self).eq` 或
// `shared.eq` 都一样，test-completion 抓到的），直接定义的方法没有这个问题。

/// 文本：比较、LIKE 家族（startsWith / endsWith / contains 按字面找，参数里的 % _ 转义；like 是原样的模式）、字符串函数。
pub fn Text(comptime S: type) type {
    return struct {
        s: S = undefined,

        /// 对多导航里（按它的 orderBy）第 i 条（从 0 起）的这一列，没有时是 NULL：
        /// `up.title.nth(u.posts().orderBy(.{up.id.desc()}), 0)`，是个标量子查询（LIMIT 1 OFFSET i）
        pub fn nth(self: @This(), nav: anytype, i: u32) Text(SubPickSrc(@TypeOf(nav), @This())) {
            return .{ .s = .{ .m = nav, .i = i, .c = self } };
        }

        const Self = @This();
        pub const ColType = S.ColType;
        pub const what = S.what;

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return S.operand(deeper(src, &.{"s"}), lw);
        }

        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: Self, v: anytype) Cmp(.ne, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lt(self: Self, v: anytype) Cmp(.lt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn le(self: Self, v: anytype) Cmp(.le, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn gt(self: Self, v: anytype) Cmp(.gt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ge(self: Self, v: anytype) Cmp(.ge, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn in(self: Self, vs: anytype) In(Self, @TypeOf(vs), false) {
            return .{ .l = self, .r = vs };
        }
        pub fn notIn(self: Self, vs: anytype) In(Self, @TypeOf(vs), true) {
            return .{ .l = self, .r = vs };
        }
        /// 在逗号分隔的一串里：串是文本列或值（PG 写成 `CAST(列 AS TEXT) = ANY(STRING_TO_ARRAY(串, ','))`），
        /// 关系的任意条件里用：`orm.manyOn(Book, .{refs.book_self.id.inCsv(refs.reader_owner.book_ids)})`
        pub fn inCsv(self: Self, list: anytype) CsvIn(Self, @TypeOf(list)) {
            return .{ .l = self, .r = list };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: Self) Cmp(.ne, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
        /// 这一列不是 NULL 的行数（聚合）；所有行用 chain.count()
        pub fn count(self: Self) Agg(.count, Self) {
            return .{ .l = self };
        }
        pub fn max(self: Self) Agg(.max, Self) {
            return .{ .l = self };
        }
        pub fn min(self: Self) Agg(.min, Self) {
            return .{ .l = self };
        }

        pub fn like(self: Self, v: anytype) Cmp(.like, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn startsWith(self: Self, v: anytype) Cmp(.starts_with, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn endsWith(self: Self, v: anytype) Cmp(.ends_with, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn contains(self: Self, v: anytype) Cmp(.contains, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lower(self: Self) Text(Func("LOWER", Self, ColType)) {
            return .{ .s = .{ .a = self } };
        }
        pub fn upper(self: Self) Text(Func("UPPER", Self, ColType)) {
            return .{ .s = .{ .a = self } };
        }
        pub fn trim(self: Self) Text(Func("TRIM", Self, ColType)) {
            return .{ .s = .{ .a = self } };
        }
        /// 字符数
        pub fn length(self: Self) Num(Func("LENGTH", Self, Like(ColType, i32))) {
            return .{ .s = .{ .a = self } };
        }

        // ── 按字面找的否定、忽略大小写（PG 的 ILIKE）、正则（PG 的 ~ / ~*）、NULL 安全的相等 ──
        pub fn notStartsWith(self: Self, v: anytype) Cmp(.not_starts_with, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn notEndsWith(self: Self, v: anytype) Cmp(.not_ends_with, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn startsWithIgnoreCase(self: Self, v: anytype) Cmp(.starts_with_ci, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn endsWithIgnoreCase(self: Self, v: anytype) Cmp(.ends_with_ci, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn containsIgnoreCase(self: Self, v: anytype) Cmp(.contains_ci, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn matches(self: Self, re: anytype) Cmp(.regex, Self, Norm(@TypeOf(re))) {
            return .{ .l = self, .r = re };
        }
        pub fn matchesIgnoreCase(self: Self, re: anytype) Cmp(.iregex, Self, Norm(@TypeOf(re))) {
            return .{ .l = self, .r = re };
        }
        /// NULL 和 NULL 也相等（IS NOT DISTINCT FROM）；值可以是可空的
        pub fn eqNullSafe(self: Self, v: anytype) Cmp(.not_distinct, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }

        // ── 字符串函数（位置从 0 起）──
        /// 从 start 起的 len 个字符
        pub fn substring(self: Self, start: anytype, len: anytype) Text(SqlSrc(&.{ "SUBSTRING(", " FROM ", " + 1 FOR ", ")" }, Args3(Self, @TypeOf(start), @TypeOf(len)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, start, len } } };
        }
        /// 从 start 起到末尾
        pub fn substringFrom(self: Self, start: anytype) Text(SqlSrc(&.{ "SUBSTRING(", " FROM ", " + 1)" }, Args2(Self, @TypeOf(start)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, start } } };
        }
        pub fn replace(self: Self, from_text: anytype, to_text: anytype) Text(SqlSrc(&.{ "REPLACE(", ", ", ", ", ")" }, Args3(Self, @TypeOf(from_text), @TypeOf(to_text)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, from_text, to_text } } };
        }
        /// 第一次出现的位置，没有是 -1
        pub fn indexOf(self: Self, needle: anytype) Num(SqlSrc(&.{ "(STRPOS(", ", ", ") - 1)" }, Args2(Self, @TypeOf(needle)), Like(ColType, i32), .{})) {
            return .{ .s = .{ .a = .{ self, needle } } };
        }
        pub fn left(self: Self, n: anytype) Text(SqlSrc(&.{ "LEFT(", ", ", ")" }, Args2(Self, @TypeOf(n)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, n } } };
        }
        pub fn right(self: Self, n: anytype) Text(SqlSrc(&.{ "RIGHT(", ", ", ")" }, Args2(Self, @TypeOf(n)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, n } } };
        }
        /// 左边补足 n 个字符（长了截断）
        pub fn padStart(self: Self, n: anytype, fill: anytype) Text(SqlSrc(&.{ "LPAD(", ", ", ", ", ")" }, Args3(Self, @TypeOf(n), @TypeOf(fill)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, n, fill } } };
        }
        pub fn padEnd(self: Self, n: anytype, fill: anytype) Text(SqlSrc(&.{ "RPAD(", ", ", ", ", ")" }, Args3(Self, @TypeOf(n), @TypeOf(fill)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, n, fill } } };
        }
        pub fn ltrim(self: Self) Text(Func("LTRIM", Self, ColType)) {
            return .{ .s = .{ .a = self } };
        }
        pub fn rtrim(self: Self) Text(Func("RTRIM", Self, ColType)) {
            return .{ .s = .{ .a = self } };
        }
        /// 比大小：小于是 -1，相等是 0，大于是 1（按库的排序规则）
        pub fn compare(self: Self, other: anytype) Num(SqlSrc(&.{ "(CASE WHEN ", " < ", " THEN -1 WHEN ", " > ", " THEN 1 ELSE 0 END)" }, struct { Self, Norm(@TypeOf(other)), Self, Norm(@TypeOf(other)) }, Like(ColType, i32), .{ .typed = true })) {
            return .{ .s = .{ .a = .{ self, other, self, other } } };
        }
        /// 拼接：`u.name.concat(.{ "@", u.company().name.orElse("-") })`（CONCAT 把 NULL 当空串）
        pub fn concat(self: Self, items: anytype) Text(ConcatSrc(Self, @TypeOf(items))) {
            return .{ .s = .{ .a = self, .items = items } };
        }
        /// 按指定的排序规则比较 / 排序：`p.title.collate("C")`
        pub fn collate(self: Self, comptime name: []const u8) Text(SqlSrc(&.{ "(", " COLLATE \"" ++ name ++ "\")" }, struct { Self }, ColType, .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// NULL 时用 v（COALESCE）
        pub fn orElse(self: Self, v: anytype) Text(SqlSrc(&.{ "COALESCE(", ", ", ")" }, Args2(Self, @TypeOf(v)), orm.Unwrap(ColType), .{ .typed = true })) {
            return .{ .s = .{ .a = .{ self, v } } };
        }
        /// 等于 v 时是 NULL（NULLIF）
        pub fn nullIf(self: Self, v: anytype) Text(SqlSrc(&.{ "NULLIF(", ", ", ")" }, Args2(Self, @TypeOf(v)), orm.Nullable(ColType), .{ .typed = true })) {
            return .{ .s = .{ .a = .{ self, v } } };
        }
        /// 不同的值有几个（聚合）
        pub fn countDistinct(self: Self) Agg(.count_distinct, Self) {
            return .{ .l = self };
        }
        /// 拼成一串（聚合，STRING_AGG）：`p.title.joining(", ")`，可以接 `.orderBy(.{p.id})`
        pub fn joining(self: Self, comptime sep: []const u8) Joining(Self, sep, Empty) {
            return .{ .l = self, .o = .{} };
        }
    };
}

/// CONCAT(a, b, …)（来源）：第一个是文本的操作数，其余是操作数或值
fn ConcatSrc(comptime A: type, comptime Items: type) type {
    return struct {
        a: A,
        items: Items,
        pub const ColType = orm.Unwrap(A.ColType);
        pub const what = "concat(" ++ A.what ++ ", …)";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var args: []const orm.Expr = &.{A.operand(deeper(src, &.{"a"}), lw)};
            var parts: []const []const u8 = &.{"CONCAT("};
            for (@typeInfo(Items).@"struct".field_names) |i| {
                args = args ++ &[_]orm.Expr{typedArg(@FieldType(Items, i), deeper(src, &.{ "items", i }), lw)};
                parts = parts ++ &[_][]const u8{", "};
            }
            return .{ .sql = .{ .parts = parts ++ &[_][]const u8{")"}, .args = args } };
        }
    };
}

/// STRING_AGG(x, 分隔符 ORDER BY …)：聚合，没有行时是 NULL
pub fn Joining(comptime L: type, comptime sep: []const u8, comptime O: type) type {
    return struct {
        l: L,
        o: O,

        const Self = @This();
        pub const ColType = ?[]const u8;
        pub const what = "joining(" ++ L.what ++ ")";

        /// 拼接的顺序
        pub fn orderBy(self: Self, items: anytype) Joining(L, sep, @TypeOf(items)) {
            return .{ .l = self.l, .o = items };
        }

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return stringAgg(L.operand(deeper(src, &.{"l"}), lw), sep, lowerOrder(O, deeper(src, &.{"o"}), lw));
        }

        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
    };
}

fn stringAgg(comptime x: orm.Expr, comptime sep: []const u8, comptime order: []const orm.Order) orm.Expr {
    var parts: []const []const u8 = &.{"STRING_AGG("};
    var args: []const orm.Expr = &.{x};
    var tail: []const u8 = ", " ++ sqlString(sep);
    for (order, 0..) |o, i| {
        parts = parts ++ &[_][]const u8{tail ++ (if (i == 0) " ORDER BY " else ", ")};
        args = args ++ &[_]orm.Expr{o.e};
        tail = if (o.desc) " DESC" else "";
    }
    return .{ .sql = .{ .parts = parts ++ &[_][]const u8{tail ++ ")"}, .args = args, .kind = .aggregate } };
}

/// 数字：比较、区间、算术、聚合。
pub fn Num(comptime S: type) type {
    return struct {
        s: S = undefined,

        /// 对多导航里（按它的 orderBy）第 i 条（从 0 起）的这一列，没有时是 NULL：
        /// `up.title.nth(u.posts().orderBy(.{up.id.desc()}), 0)`，是个标量子查询（LIMIT 1 OFFSET i）
        pub fn nth(self: @This(), nav: anytype, i: u32) Num(SubPickSrc(@TypeOf(nav), @This())) {
            return .{ .s = .{ .m = nav, .i = i, .c = self } };
        }

        const Self = @This();
        pub const ColType = S.ColType;
        pub const what = S.what;

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return S.operand(deeper(src, &.{"s"}), lw);
        }

        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: Self, v: anytype) Cmp(.ne, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lt(self: Self, v: anytype) Cmp(.lt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn le(self: Self, v: anytype) Cmp(.le, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn gt(self: Self, v: anytype) Cmp(.gt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ge(self: Self, v: anytype) Cmp(.ge, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn in(self: Self, vs: anytype) In(Self, @TypeOf(vs), false) {
            return .{ .l = self, .r = vs };
        }
        pub fn notIn(self: Self, vs: anytype) In(Self, @TypeOf(vs), true) {
            return .{ .l = self, .r = vs };
        }
        /// 在逗号分隔的一串里：串是文本列或值（PG 写成 `CAST(列 AS TEXT) = ANY(STRING_TO_ARRAY(串, ','))`），
        /// 关系的任意条件里用：`orm.manyOn(Book, .{refs.book_self.id.inCsv(refs.reader_owner.book_ids)})`
        pub fn inCsv(self: Self, list: anytype) CsvIn(Self, @TypeOf(list)) {
            return .{ .l = self, .r = list };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: Self) Cmp(.ne, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
        /// 这一列不是 NULL 的行数（聚合）；所有行用 chain.count()
        pub fn count(self: Self) Agg(.count, Self) {
            return .{ .l = self };
        }
        pub fn max(self: Self) Agg(.max, Self) {
            return .{ .l = self };
        }
        pub fn min(self: Self) Agg(.min, Self) {
            return .{ .l = self };
        }

        /// lo <= x <= hi
        pub fn between(self: Self, lo: anytype, hi: anytype) Between(Self, Norm(@TypeOf(lo)), Norm(@TypeOf(hi))) {
            return .{ .l = self, .lo = lo, .hi = hi };
        }
        pub fn plus(self: Self, v: anytype) Arith(.add, Self, Norm(@TypeOf(v))) {
            return .{ .s = .{ .l = self, .r = v } };
        }
        pub fn minus(self: Self, v: anytype) Arith(.sub, Self, Norm(@TypeOf(v))) {
            return .{ .s = .{ .l = self, .r = v } };
        }
        pub fn times(self: Self, v: anytype) Arith(.mul, Self, Norm(@TypeOf(v))) {
            return .{ .s = .{ .l = self, .r = v } };
        }
        pub fn div(self: Self, v: anytype) Arith(.div, Self, Norm(@TypeOf(v))) {
            return .{ .s = .{ .l = self, .r = v } };
        }
        pub fn abs(self: Self) Num(Func("ABS", Self, ColType)) {
            return .{ .s = .{ .a = self } };
        }
        /// 聚合（groupBy 的 select / having 里用，接 over(…) 就是窗口函数）
        pub fn sum(self: Self) Agg(.sum, Self) {
            return .{ .l = self };
        }
        pub fn avg(self: Self) Agg(.avg, Self) {
            return .{ .l = self };
        }
        /// 不同的值有几个（聚合）
        pub fn countDistinct(self: Self) Agg(.count_distinct, Self) {
            return .{ .l = self };
        }
        /// NULL 和 NULL 也相等（IS NOT DISTINCT FROM）；值可以是可空的
        pub fn eqNullSafe(self: Self, v: anytype) Cmp(.not_distinct, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }

        // ── 数学函数 ──
        /// 四舍五入到 digits 位小数
        pub fn round(self: Self, digits: anytype) Num(SqlSrc(&.{ "ROUND(CAST(", " AS numeric), ", ")" }, Args2(Self, @TypeOf(digits)), RoundType(ColType), .{})) {
            return .{ .s = .{ .a = .{ self, digits } } };
        }
        /// 截断到 digits 位小数
        pub fn truncate(self: Self, digits: anytype) Num(SqlSrc(&.{ "TRUNC(CAST(", " AS numeric), ", ")" }, Args2(Self, @TypeOf(digits)), RoundType(ColType), .{})) {
            return .{ .s = .{ .a = .{ self, digits } } };
        }
        pub fn floor(self: Self) Num(SqlSrc(&.{ "FLOOR(CAST(", " AS numeric))" }, struct { Self }, RoundType(ColType), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn ceil(self: Self) Num(SqlSrc(&.{ "CEIL(CAST(", " AS numeric))" }, struct { Self }, RoundType(ColType), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// -1 / 0 / 1
        pub fn sign(self: Self) Num(SqlSrc(&.{ "SIGN(CAST(", " AS numeric))" }, struct { Self }, RoundType(ColType), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 余数
        pub fn mod(self: Self, v: anytype) Num(SqlSrc(&.{ "MOD(", ", ", ")" }, Args2(Self, @TypeOf(v)), ColType, .{})) {
            return .{ .s = .{ .a = .{ self, v } } };
        }
        pub fn power(self: Self, v: anytype) Num(SqlSrc(&.{ "POWER(CAST(", " AS double precision), ", ")" }, Args2(Self, @TypeOf(v)), Like(ColType, f64), .{})) {
            return .{ .s = .{ .a = .{ self, v } } };
        }
        pub fn sqrt(self: Self) Num(SqlSrc(&.{ "SQRT(CAST(", " AS double precision))" }, struct { Self }, Like(ColType, f64), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 自然对数
        pub fn ln(self: Self) Num(SqlSrc(&.{ "LN(CAST(", " AS double precision))" }, struct { Self }, Like(ColType, f64), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn log10(self: Self) Num(SqlSrc(&.{ "LOG(CAST(", " AS double precision))" }, struct { Self }, Like(ColType, f64), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 以 base 为底的对数
        pub fn log(self: Self, base: anytype) Num(SqlSrc(&.{ "(LN(CAST(", " AS double precision)) / LN(", "))" }, Args2(Self, @TypeOf(base)), Like(ColType, f64), .{})) {
            return .{ .s = .{ .a = .{ self, base } } };
        }
        /// atan2(self, x)：点 (x, self) 的极角
        pub fn atan2(self: Self, x: anytype) Num(SqlSrc(&.{ "ATAN2(CAST(", " AS double precision), ", ")" }, Args2(Self, @TypeOf(x)), Like(ColType, f64), .{ .typed = true })) {
            return .{ .s = .{ .a = .{ self, x } } };
        }

        // ── 类型转换、NULL 处理 ──
        pub fn castText(self: Self) Text(SqlSrc(&.{ "CAST(", " AS text)" }, struct { Self }, Like(ColType, []const u8), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn castFloat(self: Self) Num(SqlSrc(&.{ "CAST(", " AS double precision)" }, struct { Self }, Like(ColType, f64), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn castDecimal(self: Self, comptime precision: u8, comptime scale: u8) Num(SqlSrc(&.{ "CAST(", std.fmt.comptimePrint(" AS numeric({d}, {d}))", .{ precision, scale }) }, struct { Self }, Like(ColType, orm.Decimal(precision, scale)), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// NULL 时用 v（COALESCE）
        pub fn orElse(self: Self, v: anytype) Num(SqlSrc(&.{ "COALESCE(", ", ", ")" }, Args2(Self, @TypeOf(v)), orm.Unwrap(ColType), .{ .typed = true })) {
            return .{ .s = .{ .a = .{ self, v } } };
        }
        /// 等于 v 时是 NULL（NULLIF）
        pub fn nullIf(self: Self, v: anytype) Num(SqlSrc(&.{ "NULLIF(", ", ", ")" }, Args2(Self, @TypeOf(v)), orm.Nullable(ColType), .{ .typed = true })) {
            return .{ .s = .{ .a = .{ self, v } } };
        }
    };
}

/// 时间：比较、区间、排序、count / max / min、日期函数。时刻（orm.DateTime）按 UTC 取年月日、截断、格式化，
/// 不看连接的时区；日期（orm.Date）就是日期。
pub fn Time(comptime S: type) type {
    return struct {
        s: S = undefined,

        /// 对多导航里（按它的 orderBy）第 i 条（从 0 起）的这一列，没有时是 NULL：
        /// `up.title.nth(u.posts().orderBy(.{up.id.desc()}), 0)`，是个标量子查询（LIMIT 1 OFFSET i）
        pub fn nth(self: @This(), nav: anytype, i: u32) Time(SubPickSrc(@TypeOf(nav), @This())) {
            return .{ .s = .{ .m = nav, .i = i, .c = self } };
        }

        const Self = @This();
        pub const ColType = S.ColType;
        pub const what = S.what;
        const is_date = orm.Unwrap(ColType) == orm.Date;
        // 不带时区的日期时间（orm.LocalDateTime）是 PG 的 timestamp：就是墙上的时间，不换算时区
        const is_local = orm.Unwrap(ColType) == orm.LocalDateTime;
        const at_utc = if (is_date or is_local) "" else " AT TIME ZONE 'UTC'";
        const pg_type = if (is_date) "date" else if (is_local) "timestamp" else "timestamptz";

        fn PartOf(comptime field: []const u8) type {
            return Num(SqlSrc(&.{ "CAST(EXTRACT(" ++ field ++ " FROM ", at_utc ++ ") AS integer)" }, struct { Self }, Like(ColType, i32), .{}));
        }

        fn Added(comptime unit: TimeUnit, comptime N: type) type {
            const arg = " + make_interval(" ++ intervalArg(unit) ++ " => ";
            const parts: []const []const u8 = if (is_date) &.{ "CAST((", arg, ")) AS date)" } else &.{ "(", arg, "))" };
            return Time(SqlSrc(parts, Args2(Self, N), ColType, .{}));
        }

        // ── 日期的部分 ──
        pub fn year(self: Self) PartOf("YEAR") {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn month(self: Self) PartOf("MONTH") {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn day(self: Self) PartOf("DAY") {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn hour(self: Self) PartOf("HOUR") {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn minute(self: Self) PartOf("MINUTE") {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 秒（整数，不含小数）
        pub fn second(self: Self) Num(SqlSrc(&.{ "CAST(FLOOR(EXTRACT(SECOND FROM ", at_utc ++ ")) AS integer)" }, struct { Self }, Like(ColType, i32), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 一年里的第几天（从 1 起）
        pub fn dayOfYear(self: Self) PartOf("DOY") {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 星期几：星期日是 0
        pub fn dayOfWeek(self: Self) PartOf("DOW") {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 星期几（ISO）：星期一是 1，星期日是 7
        pub fn isoDayOfWeek(self: Self) PartOf("ISODOW") {
            return .{ .s = .{ .a = .{self} } };
        }

        // ── 加减、相差、格式化、截断 ──
        pub fn addYears(self: Self, n: anytype) Added(.year, @TypeOf(n)) {
            return .{ .s = .{ .a = .{ self, n } } };
        }
        pub fn addMonths(self: Self, n: anytype) Added(.month, @TypeOf(n)) {
            return .{ .s = .{ .a = .{ self, n } } };
        }
        pub fn addDays(self: Self, n: anytype) Added(.day, @TypeOf(n)) {
            return .{ .s = .{ .a = .{ self, n } } };
        }
        pub fn addHours(self: Self, n: anytype) Added(.hour, @TypeOf(n)) {
            return .{ .s = .{ .a = .{ self, n } } };
        }
        pub fn addMinutes(self: Self, n: anytype) Added(.minute, @TypeOf(n)) {
            return .{ .s = .{ .a = .{ self, n } } };
        }
        /// 加上 amount 个 unit（amount 可以是列）：`u.created_at.add(u.age, .day)`
        pub fn add(self: Self, amount: anytype, comptime unit: TimeUnit) Added(unit, @TypeOf(amount)) {
            return .{ .s = .{ .a = .{ self, amount } } };
        }
        /// 相差的天数（按日历，不看时刻）：self 的日期减去 other 的日期
        pub fn diffDays(self: Self, other: anytype) Num(SqlSrc(&.{ "(CAST((", at_utc ++ ") AS date) - CAST((CAST(", " AS " ++ pg_type ++ ")" ++ at_utc ++ ") AS date))" }, Args2(Self, @TypeOf(other)), Like(ColType, i32), .{})) {
            return .{ .s = .{ .a = .{ self, other } } };
        }
        /// self - other 有几个 unit（向零取整）；只用在时刻上，日期用 diffDays
        pub fn diff(self: Self, other: anytype, comptime unit: TimeUnit) Num(SqlSrc(&.{ "CAST(TRUNC(EXTRACT(EPOCH FROM (", " - CAST(", " AS " ++ pg_type ++ "))) / " ++ unitSeconds(unit) ++ ") AS bigint)" }, Args2(Self, @TypeOf(other)), Like(ColType, i64), .{})) {
            if (is_date) @compileError("diff(...) is for date-times; use diffDays on dates");
            return .{ .s = .{ .a = .{ self, other } } };
        }
        /// 格式化成文字：`yyyy/MM/dd HH:mm:ss`（yyyy yy MM dd HH hh mm ss SSS a，其余原样）
        pub fn format(self: Self, comptime pattern: []const u8) Text(SqlSrc(&.{ "TO_CHAR(", at_utc ++ ", " ++ sqlString(toCharPattern(pattern)) ++ ")" }, struct { Self }, Like(ColType, []const u8), .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// 截断到单位的开头（周从星期一算）：`u.created_at.dateTrunc(.month)`
        pub fn dateTrunc(self: Self, comptime unit: TimeUnit) Time(SqlSrc(if (is_date) &.{ "CAST(DATE_TRUNC('" ++ @tagName(unit) ++ "', ", ") AS date)" } else if (is_local) &.{ "DATE_TRUNC('" ++ @tagName(unit) ++ "', ", ")" } else &.{ "(DATE_TRUNC('" ++ @tagName(unit) ++ "', ", " AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')" }, struct { Self }, ColType, .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        /// NULL 时用 v（COALESCE）
        pub fn orElse(self: Self, v: anytype) Time(SqlSrc(&.{ "COALESCE(", ", ", ")" }, Args2(Self, @TypeOf(v)), orm.Unwrap(ColType), .{ .typed = true })) {
            return .{ .s = .{ .a = .{ self, v } } };
        }
        /// NULL 和 NULL 也相等（IS NOT DISTINCT FROM）；值可以是可空的
        pub fn eqNullSafe(self: Self, v: anytype) Cmp(.not_distinct, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return S.operand(deeper(src, &.{"s"}), lw);
        }

        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: Self, v: anytype) Cmp(.ne, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lt(self: Self, v: anytype) Cmp(.lt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn le(self: Self, v: anytype) Cmp(.le, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn gt(self: Self, v: anytype) Cmp(.gt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ge(self: Self, v: anytype) Cmp(.ge, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn in(self: Self, vs: anytype) In(Self, @TypeOf(vs), false) {
            return .{ .l = self, .r = vs };
        }
        pub fn notIn(self: Self, vs: anytype) In(Self, @TypeOf(vs), true) {
            return .{ .l = self, .r = vs };
        }
        /// 在逗号分隔的一串里：串是文本列或值（PG 写成 `CAST(列 AS TEXT) = ANY(STRING_TO_ARRAY(串, ','))`），
        /// 关系的任意条件里用：`orm.manyOn(Book, .{refs.book_self.id.inCsv(refs.reader_owner.book_ids)})`
        pub fn inCsv(self: Self, list: anytype) CsvIn(Self, @TypeOf(list)) {
            return .{ .l = self, .r = list };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: Self) Cmp(.ne, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        /// lo <= x <= hi
        pub fn between(self: Self, lo: anytype, hi: anytype) Between(Self, Norm(@TypeOf(lo)), Norm(@TypeOf(hi))) {
            return .{ .l = self, .lo = lo, .hi = hi };
        }
        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
        pub fn count(self: Self) Agg(.count, Self) {
            return .{ .l = self };
        }
        pub fn max(self: Self) Agg(.max, Self) {
            return .{ .l = self };
        }
        pub fn min(self: Self) Agg(.min, Self) {
            return .{ .l = self };
        }
    };
}

/// 其他（布尔、枚举、JSON……）：只有比较和排序。
pub fn Basic(comptime S: type) type {
    return struct {
        s: S = undefined,

        /// 对多导航里（按它的 orderBy）第 i 条（从 0 起）的这一列，没有时是 NULL：
        /// `up.title.nth(u.posts().orderBy(.{up.id.desc()}), 0)`，是个标量子查询（LIMIT 1 OFFSET i）
        pub fn nth(self: @This(), nav: anytype, i: u32) Basic(SubPickSrc(@TypeOf(nav), @This())) {
            return .{ .s = .{ .m = nav, .i = i, .c = self } };
        }

        const Self = @This();
        pub const ColType = S.ColType;
        pub const what = S.what;

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return S.operand(deeper(src, &.{"s"}), lw);
        }

        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: Self, v: anytype) Cmp(.ne, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn in(self: Self, vs: anytype) In(Self, @TypeOf(vs), false) {
            return .{ .l = self, .r = vs };
        }
        pub fn notIn(self: Self, vs: anytype) In(Self, @TypeOf(vs), true) {
            return .{ .l = self, .r = vs };
        }
        /// 在逗号分隔的一串里：串是文本列或值（PG 写成 `CAST(列 AS TEXT) = ANY(STRING_TO_ARRAY(串, ','))`），
        /// 关系的任意条件里用：`orm.manyOn(Book, .{refs.book_self.id.inCsv(refs.reader_owner.book_ids)})`
        pub fn inCsv(self: Self, list: anytype) CsvIn(Self, @TypeOf(list)) {
            return .{ .l = self, .r = list };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: Self) Cmp(.ne, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
        pub fn count(self: Self) Agg(.count, Self) {
            return .{ .l = self };
        }
        /// 不同的值有几个（聚合）
        pub fn countDistinct(self: Self) Agg(.count_distinct, Self) {
            return .{ .l = self };
        }
        /// NULL 和 NULL 也相等（IS NOT DISTINCT FROM）；值可以是可空的
        pub fn eqNullSafe(self: Self, v: anytype) Cmp(.not_distinct, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
    };
}

// ───────── 数组列、JSON 列 ─────────

/// 数组列（orm.Array）
pub fn ArrCol(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return Arr(ColSrc(scope, path, field, T, nullable));
}

/// 数组：含不含某个元素、全含 / 含其一、元素个数；另有比较、排序。
/// PG 写成 `$1 = ANY(列)`、`列 @> $2`、`列 && $3`、`cardinality(列)`
pub fn Arr(comptime S: type) type {
    return struct {
        s: S = undefined,

        const Self = @This();
        pub const ColType = S.ColType;
        pub const what = S.what;
        /// 元素的类型
        pub const Elem = orm.Unwrap(S.ColType).Elem;

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return S.operand(deeper(src, &.{"s"}), lw);
        }

        /// 有这个元素
        pub fn has(self: Self, v: anytype) ArrHas(Self, Norm(@TypeOf(v))) {
            return .{ .x = self, .v = v };
        }
        /// 这些元素都有（`@>`）
        pub fn hasAll(self: Self, vs: []const Elem) ArrSet(Self, " @> ") {
            return .{ .x = self, .v = .{ .items = vs } };
        }
        /// 至少有一个（`&&`）
        pub fn hasAny(self: Self, vs: []const Elem) ArrSet(Self, " && ") {
            return .{ .x = self, .v = .{ .items = vs } };
        }
        /// 元素个数（列是 NULL 时是 NULL）
        pub fn arrayLength(self: Self) Num(SqlSrc(&.{ "cardinality(", ")" }, struct { Self }, ?i64, .{})) {
            return .{ .s = .{ .a = .{self} } };
        }
        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: Self) Cmp(.ne, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
    };
}

fn ArrHas(comptime X: type, comptime V: type) type {
    return struct {
        x: X,
        v: V,
        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            orm.checkOperand(X.Elem, V, X.what ++ ".has");
            return orm.sqlExpr(&.{ "(", " = ANY(", "))" }, &.{ lw.param(deeper(src, &.{"v"})), X.operand(deeper(src, &.{"x"}), lw) });
        }
    };
}

/// 和一组元素比：参数是数组字面量（orm.Array 编码）
fn ArrSet(comptime X: type, comptime op: []const u8) type {
    return struct {
        x: X,
        v: orm.Array(X.Elem),
        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return orm.sqlExpr(&.{ "(", op, ")" }, &.{ X.operand(deeper(src, &.{"x"}), lw), lw.param(deeper(src, &.{"v"})) });
        }
    };
}

/// JSON 列（没有自己的 toSql 的结构体 / 切片）
pub fn JsonCol(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return Json(ColSrc(scope, path, field, T, nullable));
}

/// JSON：按路径取值（路径是 `.{ .profile, .age }`、`.{ .items, 0, .name }`，按列的 Zig 类型在编译期检查，
/// 取出的值带类型）、在 UPDATE 里改一部分（jsonSet / jsonAppend / jsonRemove / jsonMerge，结果还是这一列，能接着改）、
/// 按数组元素过滤（jsonSome）。PG 写成 `#>` / `#>>` / `jsonb_set` / `#-` / `||` / `jsonb_to_recordset`
pub fn Json(comptime S: type) type {
    return struct {
        s: S = undefined,

        const Self = @This();
        pub const ColType = S.ColType;
        pub const what = S.what;
        /// 列的 Zig 类型（拆掉可空）
        pub const Doc = orm.Unwrap(S.ColType);

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return S.operand(deeper(src, &.{"s"}), lw);
        }

        /// 路径上的对象或数组（JSON 解码成路径上的 Zig 类型）；标量用 jsonText / jsonNumber / jsonBoolean
        pub fn json(self: Self, comptime path: anytype) Basic(JsonGet(Self, path, .json)) {
            return .{ .s = .{ .x = self } };
        }
        /// 路径上的值写成文字（没有是 NULL）
        pub fn jsonText(self: Self, comptime path: anytype) Text(JsonGet(Self, path, .text)) {
            return .{ .s = .{ .x = self } };
        }
        /// 路径上的数字（路径的终点要是整数或浮点数）
        pub fn jsonNumber(self: Self, comptime path: anytype) Num(JsonGet(Self, path, .number)) {
            return .{ .s = .{ .x = self } };
        }
        /// 路径上的布尔
        pub fn jsonBoolean(self: Self, comptime path: anytype) Basic(JsonGet(Self, path, .boolean)) {
            return .{ .s = .{ .x = self } };
        }
        /// 路径上数组的长度
        pub fn jsonLength(self: Self, comptime path: anytype) Num(JsonGet(Self, path, .length)) {
            return .{ .s = .{ .x = self } };
        }
        /// 路径上有值（数组下标没越界、字段在）
        pub fn jsonHas(self: Self, comptime path: anytype) JsonHas(Self, path) {
            return .{ .x = self };
        }
        /// 路径上换成 v（字符串、数字、对象都按 JSON 写）：UPDATE 的 set 里 `.settings = p.settings.jsonSet(.{ .profile, .level }, 2)`
        pub fn jsonSet(self: Self, comptime path: anytype, v: anytype) Json(JsonEdit(Self, path, .set, @TypeOf(v))) {
            return .{ .s = .{ .x = self, .v = v } };
        }
        /// 路径上的数组末尾加一个元素
        pub fn jsonAppend(self: Self, comptime path: anytype, v: anytype) Json(JsonEdit(Self, path, .append, @TypeOf(v))) {
            return .{ .s = .{ .x = self, .v = v } };
        }
        /// 去掉路径上的值
        pub fn jsonRemove(self: Self, comptime path: anytype) Json(JsonEdit(Self, path, .remove, void)) {
            return .{ .s = .{ .x = self, .v = {} } };
        }
        /// 浅合并：v 的字段（顶层的键）整个换掉
        pub fn jsonMerge(self: Self, v: anytype) Json(JsonEdit(Self, .{}, .merge, @TypeOf(v))) {
            return .{ .s = .{ .x = self, .v = v } };
        }
        /// 路径上的数组里有一个元素同时满足这些条件（元素的字段用 `chain.elemText(.sku)` / `elemNum` / `elemBool`）；
        /// 路径不存在的行为假
        pub fn jsonSome(self: Self, comptime path: anytype, conds: anytype) JsonSome(Self, path, @TypeOf(conds)) {
            return .{ .x = self, .conds = conds };
        }
        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: Self) Cmp(.ne, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
    };
}

/// JSON 里沿路径走到的类型：`.字段` 走结构体，整数走数组 / 切片（可空的先拆开）
fn JsonAt(comptime T: type, comptime path: anytype) type {
    var cur = T;
    for (@typeInfo(@TypeOf(path)).@"struct".field_names) |i| {
        const item = @field(path, i);
        cur = orm.Unwrap(cur);
        if (@TypeOf(item) == @EnumLiteral()) {
            const name = @tagName(item);
            if (@typeInfo(cur) != .@"struct" or !@hasField(cur, name)) @compileError("JSON path: " ++ @typeName(cur) ++ " has no field '" ++ name ++ "'");
            cur = @FieldType(cur, name);
        } else if (@TypeOf(item) == comptime_int) {
            cur = switch (@typeInfo(cur)) {
                .pointer => |p| if (p.size == .slice and !orm.isString(cur)) p.child else @compileError("JSON path: " ++ @typeName(cur) ++ " is not an array; use a field name"),
                .array => |a| a.child,
                else => @compileError("JSON path: " ++ @typeName(cur) ++ " is not an array; use a field name"),
            };
        } else @compileError("JSON path items are .field names or array indexes, e.g. .{ .items, 0, .name }");
    }
    return cur;
}

/// 路径写成 PG 的文字数组常量：`'{items,0,name}'`
fn jsonPathLiteral(comptime path: anytype) []const u8 {
    var out: []const u8 = "'{";
    for (@typeInfo(@TypeOf(path)).@"struct".field_names, 0..) |i, k| {
        const item = @field(path, i);
        if (k > 0) out = out ++ ",";
        out = out ++ if (@TypeOf(item) == @EnumLiteral()) @tagName(item) else std.fmt.comptimePrint("{d}", .{item});
    }
    return out ++ "}'";
}

const JsonKind = enum { json, text, number, boolean, length };

/// 按路径取值（来源）
fn JsonGet(comptime X: type, comptime path: anytype, comptime kind: JsonKind) type {
    const Leaf = orm.Unwrap(JsonAt(X.Doc, path));
    const lit = jsonPathLiteral(path);
    const leafIsArray = @typeInfo(Leaf) == .array or (@typeInfo(Leaf) == .pointer and @typeInfo(Leaf).pointer.size == .slice and !orm.isString(Leaf));
    const T = switch (kind) {
        .json => if (orm.types.isJson(Leaf)) ?Leaf else @compileError("json(...): the path ends at " ++ @typeName(Leaf) ++ "; use jsonText / jsonNumber / jsonBoolean for single values"),
        .text => if (orm.types.isJson(Leaf)) @compileError("jsonText(...): the path ends at " ++ @typeName(Leaf) ++ "; use json(...)") else ?[]const u8,
        .number => if (@typeInfo(Leaf) == .int or @typeInfo(Leaf) == .float) ?f64 else @compileError("jsonNumber(...): the path ends at " ++ @typeName(Leaf) ++ ", not a number"),
        .boolean => if (Leaf == bool) ?bool else @compileError("jsonBoolean(...): the path ends at " ++ @typeName(Leaf) ++ ", not a bool"),
        .length => if (leafIsArray) ?i64 else @compileError("jsonLength(...): the path ends at " ++ @typeName(Leaf) ++ ", not an array"),
    };
    const parts: []const []const u8 = switch (kind) {
        .json => &.{ "(", " #> " ++ lit ++ ")" },
        .text => &.{ "(", " #>> " ++ lit ++ ")" },
        .number => &.{ "CAST(", " #>> " ++ lit ++ " AS double precision)" },
        .boolean => &.{ "CAST(", " #>> " ++ lit ++ " AS boolean)" },
        .length => &.{ "jsonb_array_length(", " #> " ++ lit ++ ")" },
    };
    return struct {
        x: X,
        pub const ColType = T;
        pub const what = X.what ++ "." ++ @tagName(kind) ++ "(" ++ lit ++ ")";
        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return orm.sqlExpr(parts, &.{X.operand(deeper(src, &.{"x"}), lw)});
        }
    };
}

fn JsonHas(comptime X: type, comptime path: anytype) type {
    _ = JsonAt(X.Doc, path);
    const lit = jsonPathLiteral(path);
    return struct {
        x: X,
        // 条件，也能当布尔值选出来
        pub const ColType = bool;
        pub const what = X.what ++ ".jsonHas(" ++ lit ++ ")";
        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return operand(src, lw);
        }
        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return orm.sqlExpr(&.{ "((", " #> " ++ lit ++ ") IS NOT NULL)" }, &.{X.operand(deeper(src, &.{"x"}), lw)});
        }
    };
}

/// JSON 里一个值能不能放到类型是 T 的位置：对象 / 数组要是同一类型或字段都对得上的匿名结构体，标量同列的比较规则
fn checkJsonValue(comptime T: type, comptime V: type, comptime what: []const u8) void {
    const U = orm.Unwrap(T);
    if (V == U or V == T) return;
    if (orm.types.isJson(U) and @typeInfo(U) == .@"struct" and @typeInfo(V) == .@"struct") {
        for (@typeInfo(V).@"struct".field_names) |f| {
            if (!@hasField(U, f)) @compileError(what ++ ": " ++ @typeName(U) ++ " has no field '" ++ f ++ "'");
            checkJsonValue(@FieldType(U, f), @FieldType(V, f), what ++ "." ++ f);
        }
        return;
    }
    if (orm.types.isJson(U)) {
        // 数组：空的元组、同元素的切片 / 数组都行
        if (@typeInfo(V) == .@"struct" and @typeInfo(V).@"struct".is_tuple and @typeInfo(V).@"struct".field_names.len == 0) return;
        if (@typeInfo(V) == .pointer) return;
        @compileError(what ++ ": expected " ++ @typeName(U) ++ ", got " ++ @typeName(V));
    }
    orm.checkOperand(T, Norm(V), what);
}

const JsonEditKind = enum { set, append, remove, merge };

/// 改 JSON 的一部分（来源）：结果还是整个文档（类型同列）
fn JsonEdit(comptime X: type, comptime path: anytype, comptime kind: JsonEditKind, comptime V: type) type {
    const lit = jsonPathLiteral(path);
    const Leaf = JsonAt(X.Doc, path);
    switch (kind) {
        .set => checkJsonValue(Leaf, V, X.what ++ ".jsonSet"),
        .append => {
            const L = orm.Unwrap(Leaf);
            const elem = switch (@typeInfo(L)) {
                .pointer => |p| if (p.size == .slice and !orm.isString(L)) p.child else @compileError("jsonAppend: the path ends at " ++ @typeName(L) ++ ", not an array"),
                else => @compileError("jsonAppend: the path ends at " ++ @typeName(L) ++ ", not an array"),
            };
            checkJsonValue(elem, V, X.what ++ ".jsonAppend");
        },
        .merge => checkJsonValue(X.Doc, V, X.what ++ ".jsonMerge"),
        .remove => {},
    }
    return struct {
        x: X,
        v: V,
        pub const ColType = X.ColType;
        pub const Doc = X.Doc;
        pub const what = X.what;
        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const x = X.operand(deeper(src, &.{"x"}), lw);
            return switch (kind) {
                .set => orm.sqlExpr(&.{ "jsonb_set(", ", " ++ lit ++ ", CAST(", " AS jsonb))" }, &.{ x, lw.jsonParam(deeper(src, &.{"v"})) }),
                .append => orm.sqlExpr(&.{ "jsonb_set(", ", " ++ lit ++ ", COALESCE(", " #> " ++ lit ++ ", '[]'::jsonb) || jsonb_build_array(CAST(", " AS jsonb)))" }, &.{ x, x, lw.jsonParam(deeper(src, &.{"v"})) }),
                .remove => orm.sqlExpr(&.{ "(", " #- " ++ lit ++ ")" }, &.{x}),
                .merge => orm.sqlExpr(&.{ "(", " || CAST(", " AS jsonb))" }, &.{ x, lw.jsonParam(deeper(src, &.{"v"})) }),
            };
        }
    };
}

/// jsonSome：`EXISTS (SELECT 1 FROM jsonb_to_recordset(列 #> 路径) AS eq_j(字段 类型, …) WHERE 条件)`
fn JsonSome(comptime X: type, comptime path: anytype, comptime C: type) type {
    const L = orm.Unwrap(JsonAt(X.Doc, path));
    const Elem = switch (@typeInfo(L)) {
        .pointer => |p| if (p.size == .slice and @typeInfo(p.child) == .@"struct") p.child else @compileError("jsonSome: the path must end at an array of objects, not " ++ @typeName(L)),
        else => @compileError("jsonSome: the path must end at an array of objects, not " ++ @typeName(L)),
    };
    const lit = jsonPathLiteral(path);
    return struct {
        x: X,
        conds: C,
        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const items = lowerAll(C, deeper(src, &.{"conds"}), lw);
            if (items.len == 0) @compileError("jsonSome needs a condition on the elements");
            for (items) |e| checkElemFields(Elem, e);
            var decl: []const u8 = "";
            for (@typeInfo(Elem).@"struct".field_names, @typeInfo(Elem).@"struct".field_types, 0..) |f, T, k| {
                decl = decl ++ (if (k > 0) ", " else "") ++ f ++ " " ++ orm.types.columnType(orm.Unwrap(T), "postgres");
            }
            var parts: []const []const u8 = &.{ "EXISTS (SELECT 1 FROM jsonb_to_recordset(", " #> " ++ lit ++ ") AS eq_j(" ++ decl ++ ") WHERE " };
            for (items[1..]) |_| parts = parts ++ &[_][]const u8{" AND "};
            parts = parts ++ &[_][]const u8{")"};
            return .{ .sql = .{ .parts = parts, .args = &[_]orm.Expr{X.operand(deeper(src, &.{"x"}), lw)} ++ items } };
        }
    };
}

/// jsonSome 的条件里用到的元素字段都要在元素的类型里
fn checkElemFields(comptime Elem: type, comptime e: orm.Expr) void {
    switch (e) {
        .col => |r| if (std.mem.eql(u8, r.scope, orm.elem_scope) and !@hasField(Elem, r.field)) @compileError("jsonSome: the elements (" ++ @typeName(Elem) ++ ") have no field '" ++ r.field ++ "'"),
        .cmp => |x| {
            checkElemFields(Elem, x.l.*);
            checkElemFields(Elem, x.r.*);
        },
        .all, .any => |xs| for (xs) |x| checkElemFields(Elem, x),
        .not => |x| checkElemFields(Elem, x.*),
        .is_null => |x| checkElemFields(Elem, x.e.*),
        .func => |x| for (x.args) |a| checkElemFields(Elem, a),
        .sql => |x| for (x.args) |a| checkElemFields(Elem, a),
        .arith => |x| {
            checkElemFields(Elem, x.l.*);
            checkElemFields(Elem, x.r.*);
        },
        else => {},
    }
}

/// jsonSome 里元素的一个字段：文字 / 数字 / 布尔（字段在不在元素的类型里在 jsonSome 里检查）
pub fn elemText(comptime field: @EnumLiteral()) Text(ElemSrc(@tagName(field), ?[]const u8)) {
    return .{};
}
pub fn elemNum(comptime field: @EnumLiteral()) Num(ElemSrc(@tagName(field), ?f64)) {
    return .{};
}
pub fn elemBool(comptime field: @EnumLiteral()) Basic(ElemSrc(@tagName(field), ?bool)) {
    return .{};
}

fn ElemSrc(comptime name: []const u8, comptime T: type) type {
    return struct {
        pub const ColType = T;
        pub const what = "elem." ++ name;
        pub fn operand(comptime _: []const []const u8, comptime _: *orm.Lower) orm.Expr {
            return orm.col(orm.elem_scope, "", name);
        }
    };
}

fn isNumericType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "numeric") and T.numeric;
}

/// 聚合的结果类型：count 是 i64；sum 是 ?i64 / ?f64（没有行时是 NULL）；avg 是 ?f64；max / min 是可空的列类型。
fn AggType(comptime op: orm.AggOp, comptime T: type) type {
    const U = switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
    return switch (op) {
        .count, .count_distinct => i64,
        .expr => @compileError("AggType(.expr)"),
        .sum => switch (@typeInfo(U)) {
            .int => ?i64,
            .float => ?f64,
            // 自己声明 numeric 的列类型（orm.Decimal）：和的类型就是它自己
            else => if (isNumericType(U)) ?U else @compileError("sum() needs a numeric column, got " ++ @typeName(T)),
        },
        .avg => switch (@typeInfo(U)) {
            .int, .float => ?f64,
            else => if (isNumericType(U)) ?f64 else @compileError("avg() needs a numeric column, got " ++ @typeName(T)),
        },
        .max, .min => orm.Nullable(T),
    };
}

/// 聚合：是操作数，可以比较（having）、排序、放进 select。
pub fn Agg(comptime op: orm.AggOp, comptime L: type) type {
    return AggWhere(op, L, Empty);
}

/// 只算满足条件的行的聚合（PG 的 FILTER (WHERE …)）：C 是条件的元组类型，Empty 是没有
pub fn AggWhere(comptime op: orm.AggOp, comptime L: type, comptime C: type) type {
    return struct {
        l: L,
        f: C = if (C == Empty) .{} else undefined,

        const Self = @This();
        pub const ColType = AggType(op, L.ColType);
        pub const what = @tagName(op) ++ "(" ++ L.what ++ ")";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const conds = lowerAll(C, deeper(src, &.{"f"}), lw);
            if (L == AllRows) return .{ .agg = .{ .op = op, .arg = null, .filter = conds } };
            return .{ .agg = .{ .op = op, .arg = orm.box(orm.Expr, L.operand(deeper(src, &.{"l"}), lw)), .filter = conds } };
        }

        /// 只算满足条件的行：`chain.count().filter(.{p.title.startsWith("orm")})`（PG 的 FILTER）
        pub fn filter(self: Self, conds: anytype) AggWhere(op, L, struct { C, @TypeOf(conds) }) {
            return .{ .l = self.l, .f = .{ self.f, conds } };
        }

        // 这里的方法直接定义，不用 `pub const ge = Ops(Self).ge` 这种别名：ZLS 0.17.0 在 Agg 上解析不出别名 `ge`（补全里少一项，
        // test-completion 抓到的；列、算术、count 上的别名正常，最小复现也正常，原因待查）
        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: Self, v: anytype) Cmp(.ne, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lt(self: Self, v: anytype) Cmp(.lt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn le(self: Self, v: anytype) Cmp(.le, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn gt(self: Self, v: anytype) Cmp(.gt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ge(self: Self, v: anytype) Cmp(.ge, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
        /// 窗口函数：`p.score.sum().over(.{p.user_id}, .{p.id})`（分区、排序，都可以是 .{}）
        pub fn over(self: Self, partition: anytype, order: anytype) Window(Self, @TypeOf(partition), @TypeOf(order)) {
            return .{ .f = self, .p = partition, .o = order };
        }
    };
}

/// 排名类的窗口函数：只能接 over(…)
pub fn RankFn(comptime name: []const u8) type {
    return struct {
        const Self = @This();
        pub const ColType = i64;
        pub const what = name ++ "()";

        pub fn operand(comptime _: []const []const u8, comptime _: *orm.Lower) orm.Expr {
            return .{ .func = .{ .name = name, .args = &.{} } };
        }

        pub fn over(self: Self, partition: anytype, order: anytype) Window(Self, @TypeOf(partition), @TypeOf(order)) {
            return .{ .f = self, .p = partition, .o = order };
        }
    };
}

pub fn rowNumber() RankFn("ROW_NUMBER") {
    return .{};
}
pub fn rank() RankFn("RANK") {
    return .{};
}
pub fn denseRank() RankFn("DENSE_RANK") {
    return .{};
}

/// `f OVER (PARTITION BY … ORDER BY …)`：只能放在 select 和 orderBy 里（要按它过滤得用派生表）。
pub fn Window(comptime F: type, comptime P: type, comptime O: type) type {
    return WindowFrame(F, P, O, "");
}

/// 窗口帧的一端
pub const FrameBound = enum { unbounded_preceding, current_row, unbounded_following };

fn boundSql(comptime b: FrameBound) []const u8 {
    return switch (b) {
        .unbounded_preceding => "UNBOUNDED PRECEDING",
        .current_row => "CURRENT ROW",
        .unbounded_following => "UNBOUNDED FOLLOWING",
    };
}

/// 带帧子句的窗口（frame 是 "" 时没有）
pub fn WindowFrame(comptime F: type, comptime P: type, comptime O: type, comptime frame: []const u8) type {
    return struct {
        f: F,
        p: P,
        o: O,

        const Self = @This();
        pub const ColType = F.ColType;
        pub const what = F.what ++ " over (…)";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return .{ .window = .{
                .e = orm.box(orm.Expr, F.operand(deeper(src, &.{"f"}), lw)),
                .partition = lowerOperands(P, deeper(src, &.{"p"}), lw),
                .order = lowerOrder(O, deeper(src, &.{"o"}), lw),
                .frame = frame,
            } };
        }

        /// 帧：`.rows(.unbounded_preceding, .current_row)`（累计）、`.rows(.unbounded_preceding, .unbounded_following)`（整个分区，lastValue 要用）
        pub fn rows(self: Self, comptime from_bound: FrameBound, comptime to_bound: FrameBound) WindowFrame(F, P, O, "ROWS BETWEEN " ++ boundSql(from_bound) ++ " AND " ++ boundSql(to_bound)) {
            return .{ .f = self.f, .p = self.p, .o = self.o };
        }

        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
    };
}

/// COUNT(*)：groupBy 的 select / having 里数每组的行数。
pub fn count() Agg(.count, AllRows) {
    return .{ .l = .{} };
}

/// 只能接 over(…) 的窗口函数（lag / lead / firstValue …）
pub fn WinFn(comptime parts: []const []const u8, comptime A: type, comptime T: type) type {
    return struct {
        a: A,
        const Self = @This();
        pub const ColType = T;
        pub const what = SqlSrc(parts, A, T, .{}).what;

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return SqlSrc(parts, A, T, .{}).operand(src, lw);
        }

        pub fn over(self: Self, partition: anytype, order: anytype) Window(Self, @TypeOf(partition), @TypeOf(order)) {
            return .{ .f = self, .p = partition, .o = order };
        }
    };
}

/// 前面第 n 行的值（没有是 NULL）：`chain.lag(p.title, 1).over(.{}, .{p.id})`
pub fn lag(c: anytype, n: anytype) WinFn(&.{ "LAG(", ", ", ")" }, Args2(@TypeOf(c), @TypeOf(n)), orm.Nullable(@TypeOf(c).ColType)) {
    return .{ .a = .{ c, n } };
}
/// 后面第 n 行的值（没有是 NULL）
pub fn lead(c: anytype, n: anytype) WinFn(&.{ "LEAD(", ", ", ")" }, Args2(@TypeOf(c), @TypeOf(n)), orm.Nullable(@TypeOf(c).ColType)) {
    return .{ .a = .{ c, n } };
}
/// 窗口里第一行的值
pub fn firstValue(c: anytype) WinFn(&.{ "FIRST_VALUE(", ")" }, struct { @TypeOf(c) }, @TypeOf(c).ColType) {
    return .{ .a = .{c} };
}
/// 窗口里最后一行的值（默认的帧只到当前行，要整个分区写 `.rows(.unbounded_preceding, .unbounded_following)`）
pub fn lastValue(c: anytype) WinFn(&.{ "LAST_VALUE(", ")" }, struct { @TypeOf(c) }, @TypeOf(c).ColType) {
    return .{ .a = .{c} };
}
/// 窗口里第 n 行的值（从 1 起，没有是 NULL）
pub fn nthValue(c: anytype, n: anytype) WinFn(&.{ "NTH_VALUE(", ", ", ")" }, Args2(@TypeOf(c), @TypeOf(n)), orm.Nullable(@TypeOf(c).ColType)) {
    return .{ .a = .{ c, n } };
}

/// ROLLUP / CUBE 里这一行是不是把 c 汇总掉了（小计 / 总计行是 1）
pub fn grouping(c: anytype) Num(SqlSrc(&.{ "GROUPING(", ")" }, struct { @TypeOf(c) }, i32, .{ .kind = .aggregate })) {
    return .{ .s = .{ .a = .{c} } };
}

/// 库里的当前时刻（CURRENT_TIMESTAMP）
pub fn now() Time(SqlSrc(&.{"CURRENT_TIMESTAMP"}, struct {}, orm.DateTime, .{})) {
    return .{ .s = .{ .a = .{} } };
}

/// 最大值（忽略 NULL）：`chain.greatest(.{ u.age, 20 })`
pub fn greatest(items: anytype) Num(ListFn("GREATEST", @TypeOf(items))) {
    return .{ .s = .{ .items = items } };
}
/// 最小值（忽略 NULL）
pub fn least(items: anytype) Num(ListFn("LEAST", @TypeOf(items))) {
    return .{ .s = .{ .items = items } };
}

/// NAME(a, b, …)（来源）：结果类型取第一项的（去掉可空：GREATEST / LEAST 忽略 NULL）
fn ListFn(comptime name: []const u8, comptime Items: type) type {
    const fields = @typeInfo(Items).@"struct".field_names;
    if (fields.len < 2) @compileError(name ++ " takes at least two items");
    const First = @FieldType(Items, fields[0]);
    return struct {
        items: Items,
        pub const ColType = orm.Unwrap(if (isOperand(First)) First.ColType else Norm(First));
        pub const what = name ++ "(…)";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var parts: []const []const u8 = &.{name ++ "("};
            var args: []const orm.Expr = &.{};
            for (fields, 0..) |i, k| {
                if (k > 0) parts = parts ++ &[_][]const u8{", "};
                args = args ++ &[_]orm.Expr{typedArg(@FieldType(Items, i), deeper(src, &.{ "items", i }), lw)};
            }
            return .{ .sql = .{ .parts = parts ++ &[_][]const u8{")"}, .args = args } };
        }
    };
}

/// CASE WHEN … THEN … ELSE … END：`chain.caseWhen(.{ .{ u.age.lt(18), "minor" }, .{ u.age.lt(65), "adult" } }, "unknown")`。
/// 没有 ELSE 写 null（结果可空）。分支的值是操作数或值，结果类型取第一个分支的值的类型。
/// 结果能比较、排序、放进聚合（`chain.caseWhen(.{.{ p.amount.gt("5"), 1 }}, 0).sum()`）、当分组键
pub fn caseWhen(branches: anytype, otherwise: anytype) Case(@TypeOf(branches), Norm(@TypeOf(otherwise))) {
    return .{ .b = branches, .e = otherwise };
}

pub fn Case(comptime B: type, comptime Else: type) type {
    const fields = @typeInfo(B).@"struct".field_names;
    if (fields.len == 0) @compileError("caseWhen needs at least one .{ condition, value } branch");
    const V = @FieldType(@FieldType(B, fields[0]), "1");
    const Value = if (isOperand(V)) V.ColType else if (orm.isString(V)) []const u8 else Norm(V);
    return struct {
        b: B,
        e: Else,

        const Self = @This();
        pub const ColType = if (Else == @TypeOf(null)) orm.Nullable(Value) else Value;
        pub const what = "caseWhen(…)";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var parts: []const []const u8 = &.{};
            var args: []const orm.Expr = &.{};
            var pending: []const u8 = "(CASE";
            for (fields) |i| {
                const Br = @FieldType(B, i);
                parts = parts ++ &[_][]const u8{ pending ++ " WHEN ", " THEN " };
                args = args ++ &[_]orm.Expr{
                    lowerOne(@FieldType(Br, "0"), deeper(src, &.{ "b", i, "0" }), lw),
                    typedArg(@FieldType(Br, "1"), deeper(src, &.{ "b", i, "1" }), lw),
                };
                pending = "";
            }
            if (Else != @TypeOf(null)) {
                parts = parts ++ &[_][]const u8{pending ++ " ELSE "};
                args = args ++ &[_]orm.Expr{typedArg(Else, deeper(src, &.{"e"}), lw)};
                pending = "";
            }
            return .{ .sql = .{ .parts = parts ++ &[_][]const u8{pending ++ " END)"}, .args = args } };
        }

        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: Self, v: anytype) Cmp(.ne, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lt(self: Self, v: anytype) Cmp(.lt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn le(self: Self, v: anytype) Cmp(.le, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn gt(self: Self, v: anytype) Cmp(.gt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ge(self: Self, v: anytype) Cmp(.ge, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: Self) Cmp(.ne, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
        pub fn count(self: Self) Agg(.count, Self) {
            return .{ .l = self };
        }
        pub fn sum(self: Self) Agg(.sum, Self) {
            return .{ .l = self };
        }
        pub fn avg(self: Self) Agg(.avg, Self) {
            return .{ .l = self };
        }
        pub fn max(self: Self) Agg(.max, Self) {
            return .{ .l = self };
        }
        pub fn min(self: Self) Agg(.min, Self) {
            return .{ .l = self };
        }
    };
}

/// 把文字和列拼起来：`chain.text("用户 {}，{} 岁", .{ u.name, u.age })`（CONCAT，NULL 当空串）
pub fn text(comptime fmt: []const u8, args: anytype) Text(TextFmt(fmt, @TypeOf(args))) {
    return .{ .s = .{ .a = args } };
}

fn TextFmt(comptime fmt: []const u8, comptime A: type) type {
    const pieces = splitFmt(fmt);
    const fields = @typeInfo(A).@"struct".field_names;
    if (pieces.len != fields.len + 1) @compileError("text: the format has " ++ std.fmt.comptimePrint("{d}", .{pieces.len - 1}) ++ " {} but " ++ std.fmt.comptimePrint("{d}", .{fields.len}) ++ " values were given");
    return struct {
        a: A,
        pub const ColType = []const u8;
        pub const what = "text(\"" ++ fmt ++ "\")";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var parts: []const []const u8 = &.{};
            var args: []const orm.Expr = &.{};
            var pending: []const u8 = "CONCAT(";
            var first = true;
            for (pieces, 0..) |piece, k| {
                if (piece.len > 0) {
                    pending = pending ++ (if (first) "" else ", ") ++ sqlString(piece);
                    first = false;
                }
                if (k < fields.len) {
                    parts = parts ++ &[_][]const u8{pending ++ (if (first) "" else ", ")};
                    args = args ++ &[_]orm.Expr{typedArg(@FieldType(A, fields[k]), deeper(src, &.{ "a", fields[k] }), lw)};
                    pending = "";
                    first = false;
                }
            }
            return .{ .sql = .{ .parts = parts ++ &[_][]const u8{pending ++ ")"}, .args = args } };
        }
    };
}

/// 格式串按 `{}` 切开
fn splitFmt(comptime fmt: []const u8) []const []const u8 {
    comptime {
        var out: []const []const u8 = &.{};
        var rest = fmt;
        while (std.mem.find(u8, rest, "{}")) |at| {
            out = out ++ &[_][]const u8{rest[0..at]};
            rest = rest[at + 2 ..];
        }
        return out ++ &[_][]const u8{rest};
    }
}

/// PG 专属的写法（按 PG 渲染；用在别的库上库会报错）
pub const pg = struct {
    /// jsonb 列上的键、包含、JSONPath：`chain.pg.jsonb(i.attrs).hasAnyKey(.{ "a", "c" })`
    pub fn jsonb(x: anytype) Jsonb(@TypeOf(x)) {
        return .{ .x = x };
    }

    /// 任意数组表达式上的条件：`chain.pg.array(chain.sql([]const u8, "ARRAY['a', 'b']", .{})).hasAll(.{ "a", "b" })`
    pub fn array(x: anytype) PgArray(@TypeOf(x)) {
        return .{ .x = x };
    }

    /// 全文检索（`simple` 配置：按空白和标点切词，不分语言）：`chain.pg.fulltext(p.title).matches("tips")`、`.rank("tips")`
    pub fn fulltext(x: anytype) Fulltext(@TypeOf(x)) {
        return .{ .x = x };
    }
};

pub fn PgArray(comptime X: type) type {
    return struct {
        x: X,
        const Self = @This();
        /// 这些值都在数组里（`@> ARRAY[…]`）
        pub fn hasAll(self: Self, vs: anytype) ArrayOp(" @> ARRAY[", X, @TypeOf(vs)) {
            return .{ .x = self.x, .vs = vs };
        }
        /// 至少有一个在（`&& ARRAY[…]`）
        pub fn hasAny(self: Self, vs: anytype) ArrayOp(" && ARRAY[", X, @TypeOf(vs)) {
            return .{ .x = self.x, .vs = vs };
        }
        /// 元素个数（cardinality）
        pub fn length(self: Self) Num(SqlSrc(&.{ "cardinality(", ")" }, struct { X }, ?i64, .{})) {
            return .{ .s = .{ .a = .{self.x} } };
        }
    };
}

fn ArrayOp(comptime op: []const u8, comptime X: type, comptime Vs: type) type {
    const fields = @typeInfo(Vs).@"struct".field_names;
    if (fields.len == 0) @compileError("pg.array: give at least one value");
    return struct {
        x: X,
        vs: Vs,
        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var parts: []const []const u8 = &.{"("};
            var args: []const orm.Expr = &.{X.operand(deeper(src, &.{"x"}), lw)};
            for (fields, 0..) |i, k| {
                parts = parts ++ &[_][]const u8{if (k == 0) op else ", "};
                args = args ++ &[_]orm.Expr{typedArg(@FieldType(Vs, i), deeper(src, &.{ "vs", i }), lw)};
            }
            return .{ .sql = .{ .parts = parts ++ &[_][]const u8{"])"}, .args = args } };
        }
    };
}

pub fn Fulltext(comptime X: type) type {
    return struct {
        x: X,
        const Self = @This();
        /// 包含这些词（`to_tsvector(x) @@ plainto_tsquery(q)`）
        pub fn matches(self: Self, q: anytype) Raw(bool, "(to_tsvector('simple', {}) @@ plainto_tsquery('simple', {}))", struct { X, Norm(@TypeOf(q)) }) {
            return .{ .a = .{ self.x, q } };
        }
        /// 相关度（ts_rank）
        pub fn rank(self: Self, q: anytype) Num(SqlSrc(&.{ "ts_rank(to_tsvector('simple', ", "), plainto_tsquery('simple', ", "))" }, struct { X, Norm(@TypeOf(q)) }, ?f64, .{})) {
            return .{ .s = .{ .a = .{ self.x, q } } };
        }
    };
}

pub fn Jsonb(comptime X: type) type {
    return struct {
        x: X,
        const Self = @This();

        /// 有这个顶层键（`?`）
        pub fn hasKey(self: Self, key: anytype) KeyTest(" ? ", X, struct { Norm(@TypeOf(key)) }) {
            return .{ .x = self.x, .keys = .{key} };
        }
        /// 至少有一个键（`?|`）
        pub fn hasAnyKey(self: Self, keys: anytype) KeyTest(" ?| ", X, @TypeOf(keys)) {
            return .{ .x = self.x, .keys = keys };
        }
        /// 这些键都有（`?&`）
        pub fn hasAllKeys(self: Self, keys: anytype) KeyTest(" ?& ", X, @TypeOf(keys)) {
            return .{ .x = self.x, .keys = keys };
        }
        /// 包含这个 JSON（`@>`，参数是 JSON 文字）
        pub fn contains(self: Self, json_text: []const u8) Raw(bool, "({} @> CAST({} AS jsonb))", struct { X, []const u8 }) {
            return .{ .a = .{ self.x, json_text } };
        }
        /// JSONPath 找得到（`jsonb_path_exists`）
        pub fn pathExists(self: Self, jsonpath: []const u8) Raw(bool, "jsonb_path_exists({}, CAST({} AS jsonpath))", struct { X, []const u8 }) {
            return .{ .a = .{ self.x, jsonpath } };
        }
        /// JSONPath 谓词成立（`jsonb_path_match`）
        pub fn pathMatch(self: Self, jsonpath: []const u8) Raw(bool, "jsonb_path_match({}, CAST({} AS jsonpath))", struct { X, []const u8 }) {
            return .{ .a = .{ self.x, jsonpath } };
        }
    };
}

/// jsonb 的键条件：`x ? k`、`x ?| ARRAY[k, …]`、`x ?& ARRAY[k, …]`
fn KeyTest(comptime op: []const u8, comptime X: type, comptime Keys: type) type {
    const fields = @typeInfo(Keys).@"struct".field_names;
    if (fields.len == 0) @compileError("jsonb key test needs at least one key");
    return struct {
        x: X,
        keys: Keys,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var parts: []const []const u8 = &.{"("};
            var args: []const orm.Expr = &.{X.operand(deeper(src, &.{"x"}), lw)};
            for (fields, 0..) |i, k| {
                parts = parts ++ &[_][]const u8{if (k == 0) (if (std.mem.eql(u8, op, " ? ")) op else op ++ "ARRAY[") else ", "};
                args = args ++ &[_]orm.Expr{typedArg(@FieldType(Keys, i), deeper(src, &.{ "keys", i }), lw)};
            }
            return .{ .sql = .{ .parts = parts ++ &[_][]const u8{if (std.mem.eql(u8, op, " ? ")) ")" else "])"}, .args = args } };
        }
    };
}

/// 原生 SQL 片段：`chain.sql(bool, "strpos({}, {}) > 0", .{ u.name, "li" })`。`{}` 是列、表达式（写成它们的 SQL）或值（绑定参数）；
/// T 是结果类型。片段本身是受信任的代码（不要拼外来的文字）。是 bool 时能直接当条件，也能比较、排序、放进 select
pub fn sql(comptime T: type, comptime fmt: []const u8, args: anytype) Raw(T, fmt, @TypeOf(args)) {
    return .{ .a = args };
}

pub fn Raw(comptime T: type, comptime fmt: []const u8, comptime A: type) type {
    const pieces = splitFmt(fmt);
    if (pieces.len != @typeInfo(A).@"struct".field_names.len + 1) @compileError("sql: the number of {} and of values differ in \"" ++ fmt ++ "\"");
    return struct {
        a: A,
        const Self = @This();
        pub const ColType = T;
        pub const what = "sql(\"" ++ fmt ++ "\")";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return SqlSrc(pieces, A, T, .{}).operand(src, lw);
        }

        /// 当条件用
        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            if (orm.Unwrap(T) != bool) @compileError(what ++ " is not a condition; declare it as chain.sql(bool, …)");
            return operand(src, lw);
        }

        pub fn eq(self: Self, v: anytype) Cmp(.eq, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: Self, v: anytype) Cmp(.ne, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lt(self: Self, v: anytype) Cmp(.lt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn gt(self: Self, v: anytype) Cmp(.gt, Self, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn isNull(self: Self) Cmp(.eq, Self, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn asc(self: Self) OrderItem(Self, false) {
            return .{ .l = self };
        }
        pub fn desc(self: Self) OrderItem(Self, true) {
            return .{ .l = self };
        }
    };
}

/// COUNT(*) 的参数：所有行
pub const AllRows = struct {
    pub const ColType = i64;
    pub const what = "*";

    pub fn operand(comptime _: []const []const u8, comptime _: *orm.Lower) orm.Expr {
        unreachable; // Agg 里特判成 COUNT(*)
    }
};

/// 字面量数字是编译期类型，存进表达式的字段前先定成运行期类型。
fn Norm(comptime T: type) type {
    return switch (T) {
        comptime_int => i64,
        comptime_float => f64,
        else => T,
    };
}

/// 操作数：列、算术、聚合（有 ColType 和 operand）。
fn isOperand(comptime R: type) bool {
    return @typeInfo(R) == .@"struct" and @hasDecl(R, "ColType") and @hasDecl(R, "operand");
}

fn deeper(comptime src: []const []const u8, comptime more: []const []const u8) []const []const u8 {
    return src ++ more;
}

/// 列类型自己编码条件里的值（orm.Encrypted）
fn encodesOperand(comptime T: type) bool {
    const U = orm.Unwrap(T);
    return @typeInfo(U) == .@"struct" and @hasDecl(U, "encodeOperand");
}

fn encodedCmp(comptime op: orm.CmpOp, comptime L: type, comptime lhs: orm.Expr, comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
    const U = orm.Unwrap(L.ColType);
    const searchable = @hasDecl(U, "searchable") and U.searchable;
    const pat: orm.Pattern = switch (op) {
        .eq, .ne => .none,
        .starts_with => .prefix,
        .ends_with => .suffix,
        .contains => .contains,
        .like => @compileError(L.what ++ ": like takes a raw pattern, which cannot be encrypted; use contains / startsWith / endsWith"),
        else => @compileError(L.what ++ ": " ++ @tagName(op) ++ " is meaningless on cipher text; an encrypted column only compares for equality" ++ (if (searchable) " or searches with contains / startsWith / endsWith" else "")),
    };
    if (pat != .none and !searchable) @compileError(L.what ++ ": " ++ @tagName(op) ++ " needs a searchable encrypted column (orm.Encrypted(.{ .key = ..., .searchable = true }))");
    return orm.cmp(if (pat == .none) op else .like, lhs, lw.encodedPattern(src, pat, U.encodeOperand));
}

pub fn Cmp(comptime op: orm.CmpOp, comptime L: type, comptime R: type) type {
    return struct {
        l: L,
        r: R,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const lhs = L.operand(deeper(src, &.{"l"}), lw);
            if (R == @TypeOf(null)) return .{ .is_null = .{ .e = orm.box(orm.Expr, lhs), .negated = op == .ne } };
            // NULL 安全的相等：值可以是可空的（这就是它的用处）
            if (op == .not_distinct and !isOperand(R)) {
                orm.checkOperand(L.ColType, R, L.what);
                return orm.cmp(op, lhs, lw.param(deeper(src, &.{"r"})));
            }
            // 列和列（子查询里也可以是外层的列）、列和算术式比较
            if (isOperand(R)) {
                orm.checkOperand(L.ColType, R.ColType, L.what);
                switch (op) {
                    .not_starts_with, .not_ends_with, .starts_with_ci, .ends_with_ci, .contains_ci => @compileError(L.what ++ ": " ++ @tagName(op) ++ " takes a value, not a column or expression"),
                    else => {},
                }
                return orm.cmp(op, lhs, R.operand(deeper(src, &.{"r"}), lw));
            }
            orm.checkOperand(L.ColType, R, L.what);
            // 和可空的值比：值是 null 时 `列 = NULL` 永远不成立，多半是写错了（easy-query-ts 在运行期拒绝，这边编译期）
            if (@typeInfo(R) == .optional) @compileError(L.what ++ ": comparing with an optional value (" ++ @typeName(R) ++ "); NULL never compares equal. Use isNull() / isNotNull(), or drop the condition with `if (x) |v| col.eq(v) else null`");
            // 加密列（列类型有 encodeOperand）：值在取参数时加密，只能比相等；可分段的还能按字面找
            if (comptime encodesOperand(L.ColType)) return encodedCmp(op, L, lhs, deeper(src, &.{"r"}), lw);
            // startsWith / endsWith / contains 按字面找：模式在参数里拼好（转义 % _），SQL 是 `LIKE $n`
            const pat: orm.Pattern = switch (op) {
                .starts_with, .not_starts_with, .starts_with_ci => .prefix,
                .ends_with, .not_ends_with, .ends_with_ci => .suffix,
                .contains, .contains_ci => .contains,
                else => .none,
            };
            const like_op: orm.CmpOp = switch (op) {
                .not_starts_with, .not_ends_with => .not_like,
                .starts_with_ci, .ends_with_ci, .contains_ci => .ilike,
                else => .like,
            };
            if (pat != .none) return orm.cmp(like_op, lhs, lw.pattern(deeper(src, &.{"r"}), pat));
            return orm.cmp(op, lhs, lw.param(deeper(src, &.{"r"})));
        }
    };
}

/// in 的参数是切片（或指向数组的指针）时是元素类型，元组是 null
fn ElemOf(comptime R: type) ?type {
    return switch (@typeInfo(R)) {
        .pointer => |p| switch (p.size) {
            .slice => if (orm.isString(R)) null else p.child,
            .one => if (@typeInfo(p.child) == .array and !orm.isString(R)) @typeInfo(p.child).array.child else null,
            else => null,
        },
        else => null,
    };
}

pub fn In(comptime L: type, comptime R: type, comptime negated: bool) type {
    return struct {
        l: L,
        r: R,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            // 子查询：`u.id.in(chain.from(Post).select(struct { user_id: i64 }, .{}))`，只选一列
            if (comptime isQuery(R)) {
                orm.checkOperand(L.ColType, R.ColType, L.what ++ " in");
                const q = R.nestedSpec(deeper(src, &.{"r"}), lw);
                return .{ .in_sub = .{ .e = orm.box(orm.Expr, L.operand(deeper(src, &.{"l"}), lw)), .q = orm.box(orm.SelectSpec, q), .negated = negated } };
            }
            // 运行期的切片：整个切片是一个数组参数（PG `= ANY($n)`，MySQL 渲染时展开），空切片一行都不匹配
            if (comptime ElemOf(R)) |Elem| {
                if (comptime encodesOperand(L.ColType)) @compileError(L.what ++ ": in(slice) is not supported on an encrypted column; list the values in a tuple");
                orm.checkOperand(L.ColType, Elem, L.what ++ " in");
                const e = orm.cmp(.eq_any, L.operand(deeper(src, &.{"l"}), lw), lw.list(deeper(src, &.{"r"})));
                return if (negated) .{ .not = orm.box(orm.Expr, e) } else e;
            }
            var items: []const orm.Expr = &.{};
            for (@typeInfo(R).@"struct".field_names) |i| {
                orm.checkOperand(L.ColType, Norm(@FieldType(R, i)), L.what ++ " in");
                const s = deeper(src, &.{ "r", i });
                items = items ++ &[_]orm.Expr{if (comptime encodesOperand(L.ColType)) lw.encodedPattern(s, .none, orm.Unwrap(L.ColType).encodeOperand) else lw.param(s)};
            }
            return .{ .in_list = .{ .e = orm.box(orm.Expr, L.operand(deeper(src, &.{"l"}), lw)), .items = items, .negated = negated } };
        }
    };
}

fn isQuery(comptime R: type) bool {
    return @typeInfo(R) == .@"struct" and @hasDecl(R, "nestedSpec");
}

/// 在逗号分隔的一串里（inCsv）
pub fn CsvIn(comptime L: type, comptime R: type) type {
    return struct {
        l: L,
        r: R,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const list = if (isOperand(R)) blk: {
                if (!orm.isString(orm.Unwrap(R.ColType))) @compileError(L.what ++ " inCsv: the list must be a text column");
                break :blk R.operand(deeper(src, &.{"r"}), lw);
            } else blk: {
                if (!orm.isString(R)) @compileError(L.what ++ " inCsv: the list must be text");
                break :blk lw.param(deeper(src, &.{"r"}));
            };
            return orm.sqlExpr(&.{ "CAST(", " AS TEXT) = ANY(STRING_TO_ARRAY(", ", ','))" }, &.{ L.operand(deeper(src, &.{"l"}), lw), list });
        }
    };
}

pub fn Between(comptime L: type, comptime A: type, comptime B: type) type {
    return struct {
        l: L,
        lo: A,
        hi: B,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            orm.checkOperand(L.ColType, A, L.what ++ " between");
            orm.checkOperand(L.ColType, B, L.what ++ " between");
            const e = L.operand(deeper(src, &.{"l"}), lw);
            const lo = lw.param(deeper(src, &.{"lo"}));
            const hi = lw.param(deeper(src, &.{"hi"}));
            return .{ .between = .{ .e = orm.box(orm.Expr, e), .lo = orm.box(orm.Expr, lo), .hi = orm.box(orm.Expr, hi) } };
        }
    };
}

/// 算术（来源）：另一边是参数或操作数
fn ArithSrc(comptime op: orm.ArithOp, comptime L: type, comptime R: type) type {
    return struct {
        l: L,
        r: R,

        pub const ColType = L.ColType;
        pub const what = L.what;

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const lhs = L.operand(deeper(src, &.{"l"}), lw);
            const rhs = if (isOperand(R)) R.operand(deeper(src, &.{"r"}), lw) else blk: {
                orm.checkOperand(L.ColType, R, L.what);
                break :blk lw.param(deeper(src, &.{"r"}));
            };
            return .{ .arith = .{ .op = op, .l = orm.box(orm.Expr, lhs), .r = orm.box(orm.Expr, rhs) } };
        }
    };
}

pub fn Arith(comptime op: orm.ArithOp, comptime L: type, comptime R: type) type {
    return Num(ArithSrc(op, L, R));
}

pub fn OrderItem(comptime L: type, comptime is_desc: bool) type {
    return struct {
        l: L,

        pub fn order(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Order {
            return .{ .e = L.operand(deeper(src, &.{"l"}), lw), .desc = is_desc };
        }
    };
}

/// 一对多导航。`it` 是子表的元素（easy-query-ts 里 lambda 的参数，类型是生成的引用），where / orderBy 记在导航上，
/// 再接 any / none / count（相关子查询）或 toList（select 里的对象树，第二条查询）。
pub fn ManyOf(comptime OwnerE: type, comptime Target: type, comptime scope: []const u8, comptime p: []const u8, comptime name: []const u8, comptime It: type) type {
    return ManyQ(OwnerE, Target, scope, p, name, It, Empty, Empty, void, .{});
}

/// 一对多子查询的作用域名：从根开始的一对多路径
pub fn innerScope(comptime scope: []const u8, comptime p: []const u8, comptime name: []const u8) []const u8 {
    return scope ++ "/" ++ orm.joinPath(p, name);
}

pub fn ManyQ(
    comptime OwnerE: type,
    comptime Target: type,
    comptime scope: []const u8,
    comptime p: []const u8,
    comptime name: []const u8,
    comptime It: type,
    comptime W: type,
    comptime O: type,
    /// 每个父项最多取几条（limit / first）：void 是不限，u32 是限了（条数是运行期的值 lim）
    comptime L: type,
    /// 只在这个导航上关掉的过滤条件（without）
    comptime F: orm.Filters,
) type {
    return struct {
        it: It = .{},
        w: W,
        o: O,
        lim: L,

        const Self = @This();
        pub const empty: Self = .{ .w = .{}, .o = .{}, .lim = if (L == void) {} else 0 };
        pub const Limit = L;
        pub const Element = Target;
        pub const relation: orm.Relation = orm.relationOf(OwnerE, name).?;
        pub const meta: *const orm.Rel = orm.relMeta(OwnerE, name);
        pub const inner = innerScope(scope, p, name);
        pub const outer_scope = scope;
        pub const outer_path = p;
        pub const Where = W;
        pub const Order = O;
        pub const filters = F;
        /// 声明这个关系的实体
        pub const Owner = OwnerE;

        pub fn where(self: Self, conds: anytype) ManyQ(OwnerE, Target, scope, p, name, It, struct { W, @TypeOf(conds) }, O, L, F) {
            return .{ .w = .{ self.w, conds }, .o = self.o, .lim = self.lim };
        }

        pub fn orderBy(self: Self, items: anytype) ManyQ(OwnerE, Target, scope, p, name, It, W, @TypeOf(items), L, F) {
            return .{ .w = self.w, .o = items, .lim = self.lim };
        }

        /// 只在这个导航上关掉一个过滤条件：`c.orders().without(.soft_delete).count()` 连删掉的一起数
        pub fn without(self: Self, comptime f: orm.Filter) ManyQ(OwnerE, Target, scope, p, name, It, W, O, L, F.off(f)) {
            return .{ .w = self.w, .o = self.o, .lim = self.lim };
        }

        /// 每个父项最多取 n 条（按 orderBy 的顺序），接 toList：`u.posts().orderBy(.{p.score.desc()}).limit(3).toList(.{})`。
        /// 第二条查询里用 ROW_NUMBER() OVER (PARTITION BY 关联列)，不是每个父项一条查询
        pub fn limit(self: Self, n: u32) ManyQ(OwnerE, Target, scope, p, name, It, W, O, u32, F) {
            return .{ .w = self.w, .o = self.o, .lim = n };
        }

        /// 每个父项的第一条（按 orderBy），结果里的字段声明成 `?SomeView`（没有子项时是 null）
        pub fn first(self: Self, shape: anytype) Include(ManyQ(OwnerE, Target, scope, p, name, It, W, O, u32, F), @TypeOf(shape), true) {
            return .{ .m = .{ .w = self.w, .o = self.o, .lim = 1 }, .shape = shape };
        }

        pub fn any(self: Self, conds: anytype) Exists(Self, @TypeOf(conds), false) {
            return .{ .m = self, .conds = conds };
        }

        pub fn none(self: Self, conds: anytype) Exists(Self, @TypeOf(conds), true) {
            return .{ .m = self, .conds = conds };
        }

        /// 每个子项都满足（没有子项也算）：`NOT EXISTS (… AND NOT (条件))`
        pub fn all(self: Self, conds: anytype) All(Self, @TypeOf(conds)) {
            return .{ .m = self, .conds = conds };
        }

        pub fn count(self: Self) CountOf(Self) {
            return .{ .s = .{ .m = self } };
        }

        /// 子项里一列不同的值有几个：(SELECT COUNT(DISTINCT c) FROM …)
        pub fn countDistinct(self: Self, c: anytype) Num(SubAggSrc(Self, .count_distinct, @TypeOf(c))) {
            return .{ .s = .{ .m = self, .c = c } };
        }

        /// 关联子查询里的聚合：`u.posts().sum(p.score)` 是 (SELECT SUM(score) FROM t_post WHERE user_id = …)
        pub fn sum(self: Self, c: anytype) Num(SubAggSrc(Self, .sum, @TypeOf(c))) {
            return .{ .s = .{ .m = self, .c = c } };
        }
        pub fn avg(self: Self, c: anytype) Num(SubAggSrc(Self, .avg, @TypeOf(c))) {
            return .{ .s = .{ .m = self, .c = c } };
        }
        pub fn max(self: Self, c: anytype) Num(SubAggSrc(Self, .max, @TypeOf(c))) {
            return .{ .s = .{ .m = self, .c = c } };
        }
        pub fn min(self: Self, c: anytype) Num(SubAggSrc(Self, .min, @TypeOf(c))) {
            return .{ .s = .{ .m = self, .c = c } };
        }
        /// 子项的一列拼成一串（按导航上的 orderBy），没有子项是 NULL：`u.posts().orderBy(.{p.id}).joining(p.title, ", ")`
        pub fn joining(self: Self, c: anytype, comptime sep: []const u8) Text(SubJoinSrc(Self, @TypeOf(c), sep)) {
            return .{ .s = .{ .m = self, .c = c } };
        }

        /// 聚合改成分组 join：`u.posts().groupJoin().count()`、`.sum(p.amount)`…，同一个导航（同样的 where）上的几个聚合
        /// 共用一个 `LEFT JOIN (SELECT 关联列, 聚合… GROUP BY 关联列)`，结果和关联子查询一样（对应 easy-query 的 subQueryToGroupJoin）
        pub fn groupJoin(self: Self) GroupJoin(Self) {
            return .{ .m = self };
        }

        pub fn toList(self: Self, shape: anytype) Include(Self, @TypeOf(shape), false) {
            return .{ .m = self, .shape = shape };
        }

        /// 相关子查询：本导航上 where 的条件（src 是这个导航的值在 args 里的路径）
        pub fn sub(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Sub {
            if (L != void) @compileError("limit(n) on '" ++ name ++ "' only applies to toList / first, not to any / none / count / aggregates");
            return .{ .scope = inner, .outer_scope = scope, .outer_path = p, .relation = name, .cond = lowerAll(W, deeper(src, &.{"w"}), lw), .filters = F };
        }
    };
}

pub fn Exists(comptime M: type, comptime C: type, comptime negated: bool) type {
    return struct {
        m: M,
        conds: C,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var s = M.sub(deeper(src, &.{"m"}), lw);
            s.cond = s.cond ++ lowerAll(C, deeper(src, &.{"conds"}), lw);
            return .{ .exists = .{ .sub = orm.box(orm.Sub, s), .negated = negated } };
        }
    };
}

/// 每个子项都满足：不存在不满足的子项
pub fn All(comptime M: type, comptime C: type) type {
    return struct {
        m: M,
        conds: C,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var s = M.sub(deeper(src, &.{"m"}), lw);
            const items = lowerAll(C, deeper(src, &.{"conds"}), lw);
            if (items.len == 0) @compileError(M.inner ++ ".all(...) needs a condition");
            s.cond = s.cond ++ &[_]orm.Expr{.{ .not = orm.box(orm.Expr, orm.allOf(items)) }};
            return .{ .exists = .{ .sub = orm.box(orm.Sub, s), .negated = true } };
        }
    };
}

/// 对多上取第 i 条的一列（来源）：没有第 i 条时是 NULL
fn SubPickSrc(comptime M: type, comptime C: type) type {
    return struct {
        m: M,
        i: u32,
        c: C,
        pub const ColType = orm.Nullable(C.ColType);
        pub const what = M.inner ++ ".nth()";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const s = M.sub(deeper(src, &.{"m"}), lw);
            return .{ .sub_pick = .{
                .sub = orm.box(orm.Sub, s),
                .arg = orm.box(orm.Expr, C.operand(deeper(src, &.{"c"}), lw)),
                .order = lowerOrder(M.Order, deeper(src, &.{ "m", "o" }), lw),
                .index = orm.box(orm.Expr, lw.param(deeper(src, &.{"i"}))),
            } };
        }
    };
}

/// groupJoin() 之后的聚合；条件写在导航的 where 里（进分组的语句），只数一部分用 countWhere（FILTER）
pub fn GroupJoin(comptime M: type) type {
    return struct {
        m: M,

        const Self = @This();

        pub fn count(self: Self) Num(GroupAggSrc(M, .count, void, Empty)) {
            return .{ .s = .{ .m = self.m, .c = {}, .f = .{} } };
        }
        /// 只数满足条件的子项：`COUNT(*) FILTER (WHERE …)`
        pub fn countWhere(self: Self, conds: anytype) Num(GroupAggSrc(M, .count, void, @TypeOf(conds))) {
            return .{ .s = .{ .m = self.m, .c = {}, .f = conds } };
        }
        pub fn countDistinct(self: Self, c: anytype) Num(GroupAggSrc(M, .count_distinct, @TypeOf(c), Empty)) {
            return .{ .s = .{ .m = self.m, .c = c, .f = .{} } };
        }
        pub fn sum(self: Self, c: anytype) Num(GroupAggSrc(M, .sum, @TypeOf(c), Empty)) {
            return .{ .s = .{ .m = self.m, .c = c, .f = .{} } };
        }
        pub fn avg(self: Self, c: anytype) Num(GroupAggSrc(M, .avg, @TypeOf(c), Empty)) {
            return .{ .s = .{ .m = self.m, .c = c, .f = .{} } };
        }
        pub fn max(self: Self, c: anytype) Num(GroupAggSrc(M, .max, @TypeOf(c), Empty)) {
            return .{ .s = .{ .m = self.m, .c = c, .f = .{} } };
        }
        pub fn min(self: Self, c: anytype) Num(GroupAggSrc(M, .min, @TypeOf(c), Empty)) {
            return .{ .s = .{ .m = self.m, .c = c, .f = .{} } };
        }
        /// 子项的一列拼成一串，顺序是导航上的 orderBy：`u.posts().orderBy(.{up.id}).groupJoin().joining(up.title, ",")`
        pub fn joining(self: Self, c: anytype, comptime sep: []const u8) Text(GroupJoiningSrc(M, @TypeOf(c), sep)) {
            return .{ .s = .{ .m = self.m, .c = c } };
        }
    };
}

/// 分组 join 上的 STRING_AGG（来源）：没有子项时是 NULL
fn GroupJoiningSrc(comptime M: type, comptime C: type, comptime sep: []const u8) type {
    return struct {
        m: M,
        c: C,
        pub const ColType = ?[]const u8;
        pub const what = M.inner ++ ".groupJoin().joining()";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const s = M.sub(deeper(src, &.{"m"}), lw);
            const agg = stringAgg(C.operand(deeper(src, &.{"c"}), lw), sep, lowerOrder(M.Order, deeper(src, &.{ "m", "o" }), lw));
            return .{ .group_agg = .{ .sub = orm.box(orm.Sub, s), .op = .expr, .arg = orm.box(orm.Expr, agg) } };
        }
    };
}

/// 分组 join 的一个聚合（来源）：C 是 void 时是 COUNT(*)；count 没有子项时是 0，其余是 NULL
fn GroupAggSrc(comptime M: type, comptime op: orm.AggOp, comptime C: type, comptime Fl: type) type {
    return struct {
        m: M,
        c: C,
        f: Fl,
        pub const ColType = if (C == void or op == .count_distinct) i64 else AggType(op, C.ColType);
        pub const what = M.inner ++ ".groupJoin()." ++ @tagName(op) ++ "()";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const s = M.sub(deeper(src, &.{"m"}), lw);
            const arg: ?*const orm.Expr = if (C == void) null else orm.box(orm.Expr, C.operand(deeper(src, &.{"c"}), lw));
            return .{ .group_agg = .{ .sub = orm.box(orm.Sub, s), .op = op, .arg = arg, .filter = lowerAll(Fl, deeper(src, &.{"f"}), lw) } };
        }
    };
}

/// 一对多的子项个数（来源）：(SELECT COUNT(*) FROM …)，是个数字
fn CountSrc(comptime M: type) type {
    return struct {
        m: M,
        pub const ColType = i64;
        pub const what = M.inner ++ ".count()";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return .{ .count = orm.box(orm.Sub, M.sub(deeper(src, &.{"m"}), lw)) };
        }
    };
}

/// 一对多上的聚合子查询（来源）。没有子项时是 NULL（count 是 0，用 CountSrc）。
/// 结果都当数字用（Num）；文本列的 max / min 只能比较和取出，算术会在降 IR 时报类型不对。
fn SubAggSrc(comptime M: type, comptime op: orm.AggOp, comptime C: type) type {
    return struct {
        m: M,
        c: C,
        pub const ColType = AggType(op, C.ColType);
        pub const what = M.inner ++ "." ++ @tagName(op) ++ "()";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const s = M.sub(deeper(src, &.{"m"}), lw);
            return .{ .sub_agg = .{ .sub = orm.box(orm.Sub, s), .op = op, .arg = orm.box(orm.Expr, C.operand(deeper(src, &.{"c"}), lw)) } };
        }
    };
}

/// 一对多上的 STRING_AGG 子查询（来源）：顺序是导航上的 orderBy
fn SubJoinSrc(comptime M: type, comptime C: type, comptime sep: []const u8) type {
    return struct {
        m: M,
        c: C,
        pub const ColType = ?[]const u8;
        pub const what = M.inner ++ ".joining()";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const s = M.sub(deeper(src, &.{"m"}), lw);
            const agg = stringAgg(C.operand(deeper(src, &.{"c"}), lw), sep, lowerOrder(M.Order, deeper(src, &.{ "m", "o" }), lw));
            return .{ .sub_agg = .{ .sub = orm.box(orm.Sub, s), .op = .expr, .arg = orm.box(orm.Expr, agg) } };
        }
    };
}

/// select 里的 `u.posts.toList(形状)`：第二条查询按父键取回子项，拼成对象树。
/// single：`first(形状)`，字段是一个可空的对象而不是切片。
pub fn Include(comptime M: type, comptime S: type, comptime single: bool) type {
    return struct {
        m: M,
        shape: S,
        pub const Nav = M;
        pub const Shape = S;
        pub const one = single;
    };
}

pub fn or_(items: anytype) Or(@TypeOf(items)) {
    return .{ .items = items };
}

pub fn Or(comptime T: type) type {
    return struct {
        items: T,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var alts: []const orm.Expr = &.{};
            for (@typeInfo(T).@"struct".field_names) |i| alts = alts ++ &[_]orm.Expr{lowerOne(@FieldType(T, i), deeper(src, &.{ "items", i }), lw)};
            return .{ .any = alts };
        }
    };
}

pub fn not_(x: anytype) Not(@TypeOf(x)) {
    return .{ .x = x };
}

pub fn Not(comptime X: type) type {
    return struct {
        x: X,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return .{ .not = orm.box(orm.Expr, lowerOne(X, deeper(src, &.{"x"}), lw)) };
        }
    };
}

// ───────── 降到 IR ─────────

/// 一项条件：元组是一组 AND；可空的是可选条件（值为 null 就不加，`if (x) |v| … else null`）。
fn lowerOne(comptime X: type, comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
    switch (@typeInfo(X)) {
        .optional => |o| {
            return lw.optional(src, lowerOne(o.child, deeper(src, &.{"?"}), lw));
        },
        .@"struct" => if (isGroup(X)) return orm.allOf(lowerAll(X, src, lw)),
        else => {},
    }
    if (!@hasDecl(X, "lower")) @compileError(@typeName(X) ++ " is not a condition (missing .eq / .gt / .any …?)");
    return X.lower(src, lw);
}

/// 一组 AND；嵌套的元组（多次 where 叠起来的）展平成同一层，顶层的可选条件才能单独跳过。
fn lowerAll(comptime T: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.Expr {
    var out: []const orm.Expr = &.{};
    for (@typeInfo(T).@"struct".field_names) |i| {
        const F = @FieldType(T, i);
        const s = deeper(src, &.{i});
        // 编译期就是 null 的可选条件（`if (x) … else null` 里 x 编译期已知为 null）：什么都不加
        if (F == @TypeOf(null)) continue;
        out = out ++ if (isGroup(F)) lowerAll(F, s, lw) else &[_]orm.Expr{lowerOne(F, s, lw)};
    }
    return out;
}

/// 一组条件是元组。只认元组：列的类型也是没有字段的结构体，把「没有字段」也当成一组的话，
/// `.where(.{u.age})` 会被悄悄忽略（test-errors 抓到过）
fn isGroup(comptime F: type) bool {
    return @typeInfo(F) == .@"struct" and @typeInfo(F).@"struct".is_tuple;
}

/// 还没有条件 / 排序：空元组
const Empty = @TypeOf(.{});

fn lowerOrder(comptime T: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.Order {
    var out: []const orm.Order = &.{};
    for (@typeInfo(T).@"struct".field_names) |i| {
        const F = @FieldType(T, i);
        const s = deeper(src, &.{i});
        out = out ++ &[_]orm.Order{if (@hasDecl(F, "order")) F.order(s, lw) else if (isOperand(F)) .{ .e = F.operand(s, lw) } else @compileError("orderBy items must be columns, .asc() or .desc()")};
    }
    return out;
}

/// one：字段是 `?Child`（first / fillOne），否则是 `[]const Child`。keys：主查询里父键的列名（复合键是几列）。
/// fill：Inc 是 fillMany / fillOne（第二条查询是给出的查询，不是导航）
const IncludeInfo = struct { field: []const u8, Inc: type, Child: type, src: []const []const u8, keys: []const []const u8, one: bool = false, fill: bool = false };
const Shape = struct { columns: []const orm.Column, includes: []const IncludeInfo };

/// `select(T, 映射)`：结果行是调用方声明的类型 T（具名的 DTO，或就地写的 `struct {…}`），ZLS 看得见、能补全。
/// T 的每个字段：
/// - 映射里给了就用映射的：列、导航、表达式、聚合、`toList`（元素类型取自这个字段），或嵌套对象的子映射（匿名字面量）；
/// - 没给：字段是结构体且有同名的多对一关系——嵌套对象（按那个关系取，外键可空时对象要声明成可空），
///   否则取同名的列（同 easy-query 的 selectAutoInclude）；
/// - 都没有、映射里多了 T 没有的字段、类型对不上（包括可能为 NULL 却声明成非可空），都是编译错误。
/// 嵌套对象的列别名是 `company__name`，可空对象另取外键 `__n_company` 判断是不是 null。
fn lowerDto(
    comptime T: type,
    comptime M: type,
    comptime Root: type,
    comptime scope: []const u8,
    comptime path: []const u8,
    comptime prefix: []const u8,
    comptime src: []const []const u8,
    /// leftJoin 进来的表：用到它们的列的值都可能是 NULL
    comptime nulls: []const []const u8,
    comptime lw: *orm.Lower,
) Shape {
    const tname = @typeName(T);
    const Owner = orm.EntityAt(Root, path);
    for (@typeInfo(M).@"struct".field_names) |name| {
        if (!@hasField(T, name)) @compileError(tname ++ " has no field '" ++ name ++ "' (it is in the select mapping)");
    }
    var cols: []const orm.Column = &.{};
    var incs: []const IncludeInfo = &.{};
    const info = @typeInfo(T).@"struct";
    for (info.field_names, info.field_types) |name, FT| {
        const what = tname ++ "." ++ name;
        const s = deeper(src, &.{name});
        const F = if (@hasField(M, name)) @FieldType(M, name) else void;
        const Obj = if (@typeInfo(FT) == .optional) @typeInfo(FT).optional.child else FT;
        const rel = orm.relationOf(Owner, name);
        const nested = @typeInfo(Obj) == .@"struct" and rel != null and rel.?.kind == .one and (F == void or !isOperand(F));
        if (F != void and @typeInfo(F) == .@"struct" and @hasDecl(F, "Shape")) {
            if (prefix.len > 0) @compileError(what ++ ": toList(...) / first(...) inside a nested object is not supported");
            const p = @typeInfo(FT);
            const Child = if (F.one) blk: {
                if (p != .optional or @typeInfo(p.optional.child) != .@"struct") @compileError(what ++ " gets a first(...); declare it as ?SomeView (null when there is no child)");
                break :blk p.optional.child;
            } else blk: {
                if (p != .pointer or p.pointer.size != .slice) @compileError(what ++ " gets a toList(...); declare it as []const SomeView");
                break :blk p.pointer.child;
            };
            const Nav = F.Nav;
            // 父键：普通的关系和多对多是 from 列，任意条件 / 直达关系是本表的主键
            const key_fields = navParentKey(Nav);
            var keys: []const []const u8 = &.{};
            for (key_fields, 0..) |kf, i| {
                const key_as = keyName(name, i);
                keys = keys ++ &[_][]const u8{key_as};
                cols = cols ++ &[_]orm.Column{.{ .e = orm.col(Nav.outer_scope, Nav.outer_path, kf), .as = key_as }};
            }
            incs = incs ++ &[_]IncludeInfo{.{ .field = name, .Inc = F, .Child = Child, .src = s, .keys = keys, .one = F.one }};
        } else if (F != void and @typeInfo(F) == .@"struct" and @hasDecl(F, "fill_query")) {
            // fillMany / fillOne：主查询取父键（任意表达式），第二条查询是给出的查询加「键在这一组里」
            if (prefix.len > 0) @compileError(what ++ ": fillMany / fillOne inside a nested object is not supported");
            const Q = F.fill_query;
            const want = if (F.one) ?Q.Row else []const Q.Row;
            if (FT != want) @compileError(what ++ " gets a " ++ (if (F.one) "fillOne" else "fillMany") ++ "; declare it as " ++ @typeName(want));
            const key_as = keyName(name, 0);
            cols = cols ++ &[_]orm.Column{.{ .e = F.Outer.operand(deeper(s, &.{"outer"}), lw), .as = key_as }};
            incs = incs ++ &[_]IncludeInfo{.{ .field = name, .Inc = F, .Child = Q.Row, .src = s, .keys = &.{key_as}, .one = F.one, .fill = true }};
        } else if (F != void and isRef(F) and @typeInfo(Obj) == .@"struct" and Obj == F.Entity) {
            // 整行：字段是实体、映射是表的引用（join 进来的表、导航），列是 `字段__列`；可空时另取主键判断是不是 null
            const at = refColumn(F, lw);
            if (touches(.{ .col = at }, nulls) and @typeInfo(FT) != .optional) @compileError(what ++ " comes from an outer join; declare it as ?" ++ @typeName(Obj));
            if (@typeInfo(FT) == .optional) {
                const pk = keyOf(Obj);
                cols = cols ++ &[_]orm.Column{.{ .e = orm.col(at.scope, at.path, pk[0]), .as = "__n_" ++ prefix ++ name }};
            }
            for (orm.columnFields(Obj)) |f| cols = cols ++ &[_]orm.Column{.{ .e = orm.col(at.scope, at.path, f), .as = prefix ++ name ++ "__" ++ f }};
        } else if (nested) {
            // 嵌套对象：沿多对一走一步，字段按同样的规则取（映射里可以给一个子映射）
            const may_null = orm.relNullable(Owner, rel.?);
            if (may_null and @typeInfo(FT) != .optional) @compileError(what ++ " is " ++ @typeName(FT) ++ " but the relation '" ++ name ++ "' may find no row; declare it as ?" ++ @typeName(FT));
            // 可空对象看目标的主键（取不到时是 NULL）；目标没有主键时看外键
            if (@typeInfo(FT) == .optional) {
                const T2 = rel.?.Target;
                const pk = orm.primaryKey(T2);
                const e = if (pk.len > 0) orm.col(scope, orm.joinPath(path, name), pk[0]) else orm.col(scope, path, rel.?.from[0]);
                cols = cols ++ &[_]orm.Column{.{ .e = e, .as = "__n_" ++ prefix ++ name }};
            }
            const sub = lowerDto(Obj, if (F == void) Empty else F, Root, scope, orm.joinPath(path, name), prefix ++ name ++ "__", s, nulls, lw);
            cols = cols ++ sub.columns;
        } else if (F != void and !isOperand(F) and @typeInfo(F) == .@"struct" and @typeInfo(FT) == .@"struct" and !orm.types.isCustom(FT)) {
            // 把几项归成一个对象（不走关系）：`.stats = .{ .posts = u.posts().count(), … }`，子映射在同一张表上取
            const sub = lowerDto(FT, F, Root, scope, path, prefix ++ name ++ "__", s, nulls, lw);
            if (sub.includes.len > 0) @compileError(what ++ ": toList(...) / first(...) inside a nested object is not supported");
            cols = cols ++ sub.columns;
        } else if (F != void) {
            if (!isOperand(F)) @compileError(what ++ ": the mapping value must be a column, an expression, an aggregate, a toList(...) or a nested mapping");
            const e = F.operand(s, lw);
            checkField(FT, if (touches(e, nulls)) orm.Nullable(F.ColType) else F.ColType, what);
            cols = cols ++ &[_]orm.Column{.{ .e = e, .as = prefix ++ name }};
        } else if (orm.isEmbedded(Owner, name)) {
            // 值对象：它的每一列，结果里拼回结构体
            checkField(FT, @FieldType(Owner, name), what);
            for (orm.columnFields(@FieldType(Owner, name))) |f| cols = cols ++ &[_]orm.Column{.{ .e = orm.col(scope, path, name ++ "__" ++ f), .as = prefix ++ name ++ "__" ++ f }};
        } else if (@hasField(Owner, name)) {
            checkField(FT, @FieldType(Owner, name), what);
            cols = cols ++ &[_]orm.Column{.{ .e = orm.col(scope, path, name), .as = prefix ++ name }};
        } else if (hasDefault(T, name)) {
            // 结果类型里有默认值、映射没给、表里也没这列的字段：取默认值（toTree 的 children、内存里算的字段）
        } else @compileError(what ++ " is not in the select mapping and " ++ @typeName(Owner) ++ " has no column with that name");
    }
    return .{ .columns = cols, .includes = incs };
}

/// 主查询里第 i 列父键的名字：`__k_posts`、`__k_posts__1`…
fn keyName(comptime field: []const u8, comptime i: usize) []const u8 {
    return if (i == 0) "__k_" ++ field else std.fmt.comptimePrint("__k_{s}__{d}", .{ field, i });
}

/// 导航在主查询一侧的父键（字段名）：任意条件 / 直达关系是本表的主键，其余是 from 列
fn navParentKey(comptime Nav: type) []const []const u8 {
    const r = Nav.relation;
    if (r.on != null or r.path.len > 0 or r.from.len == 0) return keyOf(Nav.Owner);
    return r.from;
}

/// 表的引用（refgen 生成的结构体）
fn isRef(comptime F: type) bool {
    return @typeInfo(F) == .@"struct" and @hasDecl(F, "Entity") and @typeInfo(F).@"struct".field_names.len > 0 and !@typeInfo(F).@"struct".is_tuple;
}

/// 引用指向的作用域和路径（拿它的第一列）
fn refColumn(comptime F: type, comptime lw: *orm.Lower) orm.ColRef {
    return @FieldType(F, @typeInfo(F).@"struct".field_names[0]).operand(&.{}, lw).col;
}

/// 表达式里有没有这些作用域的列（子查询不算：COUNT 是 0，聚合本来就可空）
fn touches(comptime e: orm.Expr, comptime scopes: []const []const u8) bool {
    return switch (e) {
        .col => |r| for (scopes) |s| {
            if (std.mem.eql(u8, s, r.scope)) break true;
        } else false,
        .arith => |x| touches(x.l.*, scopes) or touches(x.r.*, scopes),
        .agg => |x| if (x.arg) |a| touches(a.*, scopes) else false,
        .func => |x| for (x.args) |a| {
            if (touches(a, scopes)) break true;
        } else false,
        .window => |x| touches(x.e.*, scopes),
        else => false,
    };
}

/// 显式 join：`r` 是带别名的引用（`refs.post.as("p")`），`on` 是条件元组；filters 是这张表上关掉的过滤条件（joinWithout）。
pub fn Join(comptime kind: orm.JoinKind, comptime R: type, comptime On: type) type {
    return JoinOff(kind, R, On, .{});
}

pub fn JoinOff(comptime kind: orm.JoinKind, comptime R: type, comptime On: type, comptime filters: orm.Filters) type {
    return struct {
        r: R,
        on: On,

        pub const Kind = kind;
        pub const Ref = R;
        pub const Cond = On;
        pub const off = filters;

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.JoinSpec {
            if (@typeInfo(R) != .@"struct" or !@hasDecl(R, "Entity")) @compileError("join needs a table reference such as refs.post.as(\"p\")");
            // 派生表：先降子查询（它的参数在 ON 的前面）
            if (@hasDecl(R, "sub_query")) {
                const q = R.sub_query.subquerySpec(deeper(src, &.{ "r", "q" }), lw);
                const c = @FieldType(R.RefType, @typeInfo(R.RefType).@"struct".field_names[0]).operand(&.{}, lw).col;
                return .{ .kind = kind, .table = orm.tableOf(R.Entity), .scope = c.scope, .on = lowerAll(On, deeper(src, &.{"on"}), lw), .filters = filters, .source = orm.box(orm.SelectSpec, q) };
            }
            const c = @FieldType(R, @typeInfo(R).@"struct".field_names[0]).operand(&.{}, lw).col;
            if (c.path.len != 0) @compileError("join needs a table reference such as refs.post.as(\"p\"), not a navigation");
            return .{ .kind = kind, .table = orm.tableOf(R.Entity), .scope = c.scope, .on = lowerAll(On, deeper(src, &.{"on"}), lw), .filters = filters };
        }
    };
}

/// 最后一个 join 关掉过滤条件 f 之后的 join 列表类型
fn LastJoinOff(comptime J: type, comptime f: orm.Filter) type {
    if (J == Empty) @compileError("joinWithout: there is no join yet; call it right after innerJoin / leftJoin / rightJoin / crossJoin");
    const X = @FieldType(J, "1");
    return struct { @FieldType(J, "0"), JoinOff(X.Kind, X.Ref, X.Cond, X.off.off(f)) };
}

/// fillMany / fillOne：q 是第二条查询，key 是它里面的键（列），outer 是主查询里对应的值（列或表达式）
pub fn Fill(comptime Q: type, comptime K: type, comptime Out: type, comptime single: bool) type {
    if (!isOperand(K) or !isOperand(Out)) @compileError("fillMany / fillOne(key, outer): both must be columns or expressions, e.g. fillMany(p.user_id, u.id)");
    orm.checkOperand(K.ColType, Out.ColType, "fillMany / fillOne key");
    return struct {
        q: Q,
        key: K,
        outer: Out,
        pub const fill_query = Q;
        pub const Key = K;
        pub const Outer = Out;
        pub const one = single;
    };
}

/// 多次 join 叠成 `struct { 前面的, 这一个 }`，展平成列表
fn lowerJoins(comptime J: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.JoinSpec {
    if (J == Empty) return &.{};
    return lowerJoins(@FieldType(J, "0"), deeper(src, &.{"0"}), lw) ++ &[_]orm.JoinSpec{@FieldType(J, "1").lower(deeper(src, &.{"1"}), lw)};
}

/// 可能是 NULL 的表（作用域名）：left join 进来的表；right join 之前的表（含根表）
fn nullScopes(comptime joins: []const orm.JoinSpec) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (joins, 0..) |j, i| switch (j.kind) {
        .left => out = out ++ &[_][]const u8{j.scope},
        .right => {
            out = out ++ &[_][]const u8{""};
            for (joins[0..i]) |b| out = out ++ &[_][]const u8{b.scope};
        },
        else => {},
    };
    return out;
}

/// 分组查询里，select 的列要么在 groupBy 里，要么在聚合里（SQL 的规则，编译期就查）。
fn checkGrouped(comptime cols: []const orm.Column, comptime keys: []const orm.Expr) void {
    if (keys.len == 0) return;
    for (cols) |c| if (bareColumn(c.e)) |r| {
        var found = false;
        for (keys) |k| if (k == .col and std.mem.eql(u8, k.col.scope, r.scope) and std.mem.eql(u8, k.col.path, r.path) and std.mem.eql(u8, k.col.field, r.field)) {
            found = true;
        };
        if (!found) @compileError("select field '" ++ c.as ++ "': " ++ orm.joinPath(r.path, r.field) ++ " must be in groupBy(...) or inside an aggregate (sum / count / max …)");
    };
}

/// 不在聚合、子查询里的列引用
fn bareColumn(comptime e: orm.Expr) ?orm.ColRef {
    return switch (e) {
        .col => |r| r,
        .arith => |x| bareColumn(x.l.*) orelse bareColumn(x.r.*),
        else => null,
    };
}

fn lowerOperands(comptime T: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.Expr {
    var out: []const orm.Expr = &.{};
    for (@typeInfo(T).@"struct".field_names) |i| {
        const F = @FieldType(T, i);
        if (!isOperand(F)) @compileError("groupBy items must be columns or expressions");
        out = out ++ &[_]orm.Expr{F.operand(deeper(src, &.{i}), lw)};
    }
    return out;
}

/// limit / offset：值是 null 就不写
fn optionalParam(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
    return lw.optional(src, lw.param(deeper(src, &.{"?"})));
}

/// 结果字段的类型和取出来的值对不对得上：一样就行；都是整数时宽度可以不同（count() 是 i64，字段写 u32 也行），可空性要一致。
fn checkField(comptime FT: type, comptime VT: type, comptime what: []const u8) void {
    if (FT == VT) return;
    const f_opt = @typeInfo(FT) == .optional;
    const v_opt = @typeInfo(VT) == .optional;
    const F = if (f_opt) @typeInfo(FT).optional.child else FT;
    const V = if (v_opt) @typeInfo(VT).optional.child else VT;
    if (@typeInfo(F) == .int and @typeInfo(V) == .int and (f_opt or !v_opt)) return;
    if (!f_opt and v_opt) @compileError(what ++ " is " ++ @typeName(FT) ++ " but the value may be NULL (" ++ @typeName(VT) ++ "); declare it as ?" ++ @typeName(FT));
    if (f_opt and !v_opt and F == V) return;
    @compileError(what ++ " is " ++ @typeName(FT) ++ " but the value is " ++ @typeName(VT));
}

/// include 的第二条查询：根表是导航的元素（作用域名不变，形状里的引用照样解析），
/// 条件是「父键在这一组里」加导航上的 where，排序用导航上的 orderBy。
fn childPlan(comptime inc: IncludeInfo, comptime filters: orm.Filters) Plan {
    if (inc.fill) return fillPlan(inc);
    const M = inc.Inc.Nav;
    var lw: orm.Lower = .{};
    const shape = lowerDto(inc.Child, inc.Inc.Shape, M.Element, M.inner, "", "", deeper(inc.src, &.{"shape"}), &.{}, &lw);
    // 父键：普通的关系在元素上（to 列），多对多在中间表上，任意条件 / 直达关系在 JOIN 进来的本表上（主键）
    const via = M.meta.via();
    const KeyE = switch (via) {
        .none => M.Element,
        .through => M.relation.Through,
        .owner => M.Owner,
    };
    const key_fields: []const []const u8 = switch (via) {
        .none => M.relation.to,
        .through => M.relation.through_from,
        .owner => keyOf(M.Owner),
    };
    var keys: []const orm.Expr = &.{};
    var key_cols: []const orm.Column = &.{};
    for (key_fields, 0..) |f, i| {
        const e = orm.col(M.inner, if (via == .none) "" else orm.through_path, f);
        keys = keys ++ &[_]orm.Expr{e};
        key_cols = key_cols ++ &[_]orm.Column{.{ .e = e, .as = parentName(i) }};
    }
    const where = &[_]orm.Expr{keysIn(KeyE, key_fields, keys, &lw)} ++ lowerAll(M.Where, deeper(inc.src, &.{ "m", "w" }), &lw);
    const order = lowerOrder(M.Order, deeper(inc.src, &.{ "m", "o" }), &lw);
    // 每个父项前 n 条：按父键分组、按导航的 orderBy 编号，规划器外面包一层只留编号 <= n 的
    const per_group: ?orm.SelectSpec.PerGroup = if (M.Limit != void) .{ .partition = keys, .order = order, .limit = lw.param(deeper(inc.src, &.{ "m", "lim" })) } else null;
    return .{ .spec = .{
        .table = orm.tableOf(M.Element),
        .root_scope = M.inner,
        // 规划器按关系 JOIN 取父键的表、加关系上的固定条件、关掉关系上关掉的过滤条件
        .via = M.meta,
        .columns = shape.columns ++ key_cols,
        .where = where,
        // 有每个父项前 n 条时顺序在编号里（外层按 __rn 排，每个父项内就是导航的 orderBy）
        .order_by = if (per_group != null) &.{} else order,
        .filters = filters.both(M.filters),
        .per_group = per_group,
    }, .srcs = lw.srcs, .includes = shape.includes };
}

/// fillMany / fillOne 的第二条查询：给出的查询加「键在这一组里」，另取键当 __parent
fn fillPlan(comptime inc: IncludeInfo) Plan {
    const F = inc.Inc;
    const Q = F.fill_query;
    var lw: orm.Lower = .{};
    const low = Q.lowerSpec(deeper(inc.src, &.{"q"}), &lw, .fill);
    var spec = low.spec;
    const key = F.Key.operand(deeper(inc.src, &.{"key"}), &lw);
    spec.where = spec.where ++ &[_]orm.Expr{orm.cmp(.eq_any, key, lw.param(&.{"__keys"}))};
    const cols: []const orm.Column = spec.columns orelse blk: {
        var out: []const orm.Column = &.{};
        for (@typeInfo(Q.Row).@"struct".field_names) |f| out = out ++ &[_]orm.Column{.{ .e = orm.col("", "", f), .as = f }};
        break :blk out;
    };
    spec.columns = cols ++ &[_]orm.Column{.{ .e = key, .as = parentName(0) }};
    return .{ .spec = spec, .srcs = lw.srcs, .includes = low.includes };
}

/// 第二条查询里第 i 列父键的名字
fn parentName(comptime i: usize) []const u8 {
    return if (i == 0) "__parent" else std.fmt.comptimePrint("__parent{d}", .{i});
}

/// 父键在这一组里：一列是 `= ANY($n)`（参数 __keys 是值的切片），复合键是
/// `(a, b) IN (SELECT * FROM UNNEST(CAST($1 AS t1[]), CAST($2 AS t2[])))`（__keys 是元组的切片，每列一个数组参数）
fn keysIn(comptime E: type, comptime fields: []const []const u8, comptime keys: []const orm.Expr, comptime lw: *orm.Lower) orm.Expr {
    if (keys.len == 1) return orm.cmp(.eq_any, keys[0], lw.param(&.{"__keys"}));
    var parts: []const []const u8 = &.{"("};
    var args: []const orm.Expr = &.{};
    for (keys, 0..) |k, i| {
        if (i > 0) parts = parts ++ &[_][]const u8{", "};
        args = args ++ &[_]orm.Expr{k};
    }
    for (fields, 0..) |_, i| {
        parts = parts ++ &[_][]const u8{(if (i == 0) ") IN (SELECT * FROM UNNEST(CAST(" else " AS " ++ pgArray(E, fields[i - 1]) ++ "), CAST(")};
        args = args ++ &[_]orm.Expr{lw.listOf(&.{"__keys"}, std.fmt.comptimePrint("{d}", .{i}))};
    }
    return .{ .sql = .{ .parts = parts ++ &[_][]const u8{" AS " ++ pgArray(E, fields[fields.len - 1]) ++ ")))"}, .args = args } };
}

/// 一条查询的编译期产物：IR、参数从哪取、要另外跑的 toList（第二条查询）
const Plan = struct {
    spec: orm.SelectSpec,
    srcs: []const orm.Src,
    includes: []const IncludeInfo = &.{},
    /// sortBy 的候选名（和 spec.sorts 一一对应）
    sort_keys: []const []const u8 = &.{},

    /// 按方言和执行器的过滤开关规划好的模板
    fn template(comptime plan: Plan, comptime env: Env) planner.Template {
        var spec = plan.spec;
        spec.filters = spec.filters.both(env.filters);
        spec.params = plan.srcs.len;
        return planner.compile(spec, env.d);
    }

    fn render(comptime plan: Plan, comptime env: Env, args: anytype, ctx: anytype, arena: std.mem.Allocator) !planner.Statement {
        const t = comptime plan.template(env);
        const vals = try values(arena, plan.srcs, args) ++ try ctxValues(arena, t.ctx, void, ctx);
        return planner.render(arena, t, &vals);
    }
};

/// 增删改的编译期产物。entity：实体类型（on_insert / on_update 里的函数在它上）；
/// versioned：带了乐观锁的版本条件，改到 0 行是 error.VersionConflict
const WritePlan = struct {
    spec: orm.WriteSpec,
    srcs: []const orm.Src,
    entity: type,
    versioned: bool = false,

    fn template(comptime plan: WritePlan, comptime env: Env) planner.Template {
        var spec = plan.spec;
        spec.filters = spec.filters.both(env.filters);
        spec.params = plan.srcs.len;
        return planner.compileWrite(spec, env.d);
    }

    fn render(comptime plan: WritePlan, comptime env: Env, args: anytype, ctx: anytype, arena: std.mem.Allocator) !planner.Statement {
        const t = comptime plan.template(env);
        if (plan.spec.batch) {
            // 多行 insert：每行按同一组 Src 取值（Src 的路径从 `v` 起，这里的 v 是一行）；
            // 规则的值每行算一次（on_insert 的函数生成的 uuid 不能每行一样）
            const rows = try arena.alloc([]const orm.Value, args.v.len);
            for (rows, args.v) |*r, row| {
                const vals = try values(arena, plan.srcs, .{ .v = row }) ++ try ctxValues(arena, t.ctx, plan.entity, ctx);
                r.* = try arena.dupe(orm.Value, &vals);
            }
            return planner.renderRows(arena, t, rows);
        }
        const extra = try ctxValues(arena, t.ctx, plan.entity, ctx);
        const vals = try values(arena, plan.srcs, args) ++ extra;
        return planner.render(arena, t, &vals);
    }
};

/// 按什么渲染：方言，和执行器关掉的过滤条件
const Env = struct { d: planner.Dialect, filters: orm.Filters = .{} };

/// 语句的 render(target, arena)：target 是方言（`.postgres`），或执行器（按它的方言、过滤开关和上下文，就是在它上执行的那句）
fn renderTo(comptime plan: anytype, target: anytype, args: anytype, arena: std.mem.Allocator) !planner.Statement {
    const T = @TypeOf(target);
    if (T == @EnumLiteral() or T == planner.Dialect) return plan.render(.{ .d = target }, args, struct {}{}, arena);
    return plan.render(comptime envOf(T), args, ctxOf(target), arena);
}

fn Base(comptime Db: type) type {
    return if (@typeInfo(Db) == .pointer) @typeInfo(Db).pointer.child else Db;
}

/// 执行器的方言（类型上的 `pub const dialect`，编译期选定，模板按它规划）和关掉的过滤条件（`db.without(…)`）
fn envOf(comptime Db: type) Env {
    const T = Base(Db);
    if (!@hasDecl(T, "dialect")) @compileError(@typeName(T) ++ " needs `pub const dialect: planner.Dialect` (.postgres / .mysql)");
    return .{ .d = T.dialect, .filters = if (@hasDecl(T, "filters") and @TypeOf(T.filters) == orm.Filters) T.filters else .{} };
}

fn dialectOf(comptime Db: type) planner.Dialect {
    return envOf(Db).d;
}

fn CtxOf(comptime Db: type) type {
    return if (@hasField(Base(Db), "ctx")) @FieldType(Base(Db), "ctx") else struct {};
}

/// 执行器的上下文（`db.with(…)` 给的），没有就是空的
fn ctxOf(db: anytype) CtxOf(@TypeOf(db)) {
    return if (comptime @hasField(Base(@TypeOf(db)), "ctx")) db.ctx else .{};
}

/// 只读的执行器（orm.readOnly，包在外面的 with(ctx) 也算）
fn isReadOnly(comptime Db: type) bool {
    const T = Base(Db);
    if (@hasDecl(T, "read_only") and T.read_only) return true;
    if (@hasField(T, "inner") and @hasField(T, "ctx")) return isReadOnly(@FieldType(T, "inner"));
    return false;
}

fn noWrites(comptime Db: type) void {
    if (isReadOnly(Db)) @compileError("this executor is read-only (orm.readOnly); insert / update / delete / save are not allowed on it");
}

fn isTransaction(comptime Db: type) bool {
    const T = Base(Db);
    return @hasDecl(T, "transactional") and T.transactional;
}

/// 规划器加的参数的值（Template.ctx）：上下文的字段，或调用实体上的函数（`@on_insert.字段`）
fn ctxValues(arena: std.mem.Allocator, comptime names: []const []const u8, comptime E: type, ctx: anytype) ![names.len]orm.Value {
    var out: [names.len]orm.Value = undefined;
    inline for (names, 0..) |name, i| out[i] = if (comptime name[0] == '@') try ruleValue(arena, E, name, ctx) else try ctxField(arena, ctx, name);
    return out;
}

fn ctxField(arena: std.mem.Allocator, ctx: anytype, comptime name: []const u8) !orm.Value {
    if (!@hasField(@TypeOf(ctx), name)) @compileError("the executor has no context field '" ++ name ++ "' (a tenant column or orm.ctx needs it); pass it with db.with(.{ ." ++ name ++ " = … })");
    return orm.types.encode(arena, @field(ctx, name));
}

fn ruleValue(arena: std.mem.Allocator, comptime E: type, comptime name: []const u8, ctx: anytype) !orm.Value {
    const dot = comptime std.mem.findScalar(u8, name, '.').?;
    const f = @field(@field(E, name[1..dot]), name[dot + 1 ..]);
    return orm.types.encode(arena, if (@typeInfo(@TypeOf(f)).@"fn".param_types.len == 0) f() else f(ctx));
}

/// 按 Src 从调用方的值里取出参数（可选条件的 Src 取「在不在」：不在是 null）。
/// 列类型自己的 toSql、JSON 列要在 arena 里写文字
fn values(arena: std.mem.Allocator, comptime srcs: []const orm.Src, args: anytype) ![srcs.len]orm.Value {
    var out: [srcs.len]orm.Value = undefined;
    inline for (srcs, 0..) |s, i| out[i] = if (s.presence)
        (if (presentAt(args, s.path)) .{ .boolean = true } else .null)
    else if (s.list)
        try listAt(arena, args, s.path, s.elem, s.text)
    else if (s.json)
        try jsonAt(arena, args, s.path)
    else if (s.encode) |f|
        try f(arena, try valueAt(arena, args, s.path), s.pattern)
    else
        try orm.likePattern(arena, try valueAt(arena, args, s.path), s.pattern);
    return out;
}

/// 按字段路径取参数并转成 Value。返回类型固定是 Value：路径尽头可能是匿名字面量里的编译期字段（comptime_int），
/// 外层却是运行期的值，返回 comptime_int 会把整次调用拉到编译期。
fn valueAt(arena: std.mem.Allocator, v: anytype, comptime path: []const []const u8) !orm.Value {
    if (path.len == 0) return orm.types.encode(arena, v);
    // "?"：穿过可空值（可选条件本身是 null 时，它的参数也当 null，反正不会用到）
    if (comptime std.mem.eql(u8, path[0], "?")) return if (v) |x| valueAt(arena, x, path[1..]) else .null;
    return valueAt(arena, orm.fieldAt(v, path[0]), path[1..]);
}

/// 同 valueAt，路径尽头是切片：每个元素各自编码，合成一个 `.list`
fn listAt(arena: std.mem.Allocator, v: anytype, comptime path: []const []const u8, comptime elem: []const u8, comptime as_text: bool) !orm.Value {
    if (path.len == 0) {
        const out = try arena.alloc(orm.Value, v.len);
        for (v, out) |x, *o| {
            const e = if (elem.len == 0) x else orm.fieldAt(x, elem);
            o.* = if (as_text) try arrayText(arena, e) else try orm.types.encode(arena, e);
        }
        return .{ .list = out };
    }
    if (comptime std.mem.eql(u8, path[0], "?")) return if (v) |x| listAt(arena, x, path[1..], elem, as_text) else .null;
    return listAt(arena, @field(v, path[0]), path[1..], elem, as_text);
}

/// 批量写入（UNNEST）里的一个值写成文字，库里再 CAST 成列的类型：时刻写 ISO 文字，数字、布尔写字面量，
/// 文字（含 JSON、小数、日期、枚举的编码）原样，NULL 仍是 NULL
fn arrayText(arena: std.mem.Allocator, v: anytype) !orm.Value {
    const T = @TypeOf(v);
    if (@typeInfo(T) == .optional) return if (v) |x| arrayText(arena, x) else .null;
    if (T == orm.DateTime) return .{ .text = try arena.print("{f}", .{v}) };
    const e = try orm.types.encode(arena, v);
    return switch (e) {
        .null, .text => e,
        .int => |x| .{ .text = try arena.print("{d}", .{x}) },
        .float => |x| .{ .text = try arena.print("{d}", .{x}) },
        .boolean => |x| .{ .text = if (x) "true" else "false" },
        .list => error.BindWrongType,
    };
}

/// 同 valueAt，值写成 JSON 文字（typed.zig 按类型编码：字符串带引号、对象是对象）
fn jsonAt(arena: std.mem.Allocator, v: anytype, comptime path: []const []const u8) !orm.Value {
    if (path.len == 0) return orm.types.encodeJson(arena, v);
    return jsonAt(arena, @field(v, path[0]), path[1..]);
}

fn presentAt(v: anytype, comptime path: []const []const u8) bool {
    if (path.len == 0) return v != null;
    if (comptime std.mem.eql(u8, path[0], "?")) return if (v) |x| presentAt(x, path[1..]) else false;
    return presentAt(@field(v, path[0]), path[1..]);
}

/// 同一份参数值再加一个字段：第二条查询的父键数组（`__keys`）、根查询聚合的参数（`__agg`）……
fn WithField(comptime Root: type, comptime name: [:0]const u8, comptime T: type) type {
    const info = @typeInfo(Root).@"struct";
    const attrs: []const std.lang.Type.Struct.FieldAttributes = info.field_attrs;
    const names = info.field_names ++ &[_][:0]const u8{name};
    const types: [names.len]type = (info.field_types ++ &[_]type{T})[0..names.len].*;
    const all_attrs: [names.len]std.lang.Type.Struct.FieldAttributes = (attrs ++ &[_]std.lang.Type.Struct.FieldAttributes{.{}})[0..names.len].*;
    return @Struct(.auto, null, names, &types, &all_attrs);
}

fn withField(root: anytype, comptime name: [:0]const u8, v: anytype) WithField(@TypeOf(root), name, @TypeOf(v)) {
    var out: WithField(@TypeOf(root), name, @TypeOf(v)) = undefined;
    const info = @typeInfo(@TypeOf(root)).@"struct";
    inline for (info.field_names, info.field_attrs) |f, a| if (!a.@"comptime") {
        @field(out, f) = @field(root, f);
    };
    @field(out, name) = v;
    return out;
}

// ───────── 查询 ─────────

/// 请求不对（sortBy、table）和运行期规划失败的原因
pub const Diag = planner.Diag;

/// 实体的 data_scope 用：「这张表本身」的作用域（refgen 生成 `refs.note_self: Note(chain.self_scope, "", false)`）
pub const self_scope = orm.self_scope;

/// 关系的任意条件（manyOn / oneOn）用：「声明关系的表」的作用域（refgen 生成 `refs.user_owner`）
pub const owner_scope = orm.owner_scope;

/// 执行器上下文的字段当作值：`n.created_by.eq(chain.ctxValue(.user_id))`。值在渲染时从 `db.with(ctx)` 的 ctx 取，
/// 上下文里没有这个字段是编译错误。实体的 data_scope 和普通的查询里都能用
pub fn ctxValue(comptime field: @EnumLiteral()) CtxValue(@tagName(field)) {
    return .{};
}

pub fn CtxValue(comptime name: []const u8) type {
    return struct {
        pub const ColType = orm.CtxAny;
        pub const what = "ctx." ++ name;
        pub fn operand(comptime _: []const []const u8, comptime _: *orm.Lower) orm.Expr {
            return .{ .ctx = name };
        }
    };
}
/// 列表页的请求（table 用）和它的解析，见 dynamic.zig
pub const TableRequest = dynamic.TableRequest;
pub const parseTableRequest = dynamic.parseTableRequest;
/// 官方 search 的参数约定（`字段-op`、`字段-1` …）解析成列表请求
pub const parseSearchRequest = dynamic.parseSearchRequest;
pub const SearchOpts = dynamic.SearchOpts;

/// table 的白名单：`.all` 是结果里所有标量字段（键是字段名，表达式是 select 里的那一项），结构体是自己列的键 → 列或表达式，
/// void 是都不允许。值的类型用来解析请求里的文字
fn tableColumns(comptime E: type, comptime R: type, comptime columns: ?[]const orm.Column, comptime S: type) []const dynamic.Column {
    var out: []const dynamic.Column = &.{};
    if (S == void) return out;
    if (S == @EnumLiteral()) {
        if (columns) |cols| {
            // 嵌套对象、值对象的列键写成 `address.city`
            for (cols) |c| if (!std.mem.startsWith(u8, c.as, "__")) {
                out = out ++ &[_]dynamic.Column{.{ .name = dotted(c.as), .e = c.e, .T = orm.FieldAt(R, c.as) }};
            };
        } else for (orm.columnFields(E)) |f| {
            out = out ++ &[_]dynamic.Column{.{ .name = dotted(f), .e = orm.col("", "", f), .T = orm.ColumnType(E, f) }};
        }
        return out;
    }
    for (@typeInfo(S).@"struct".field_names) |k| {
        const F = @FieldType(S, k);
        if (!isOperand(F)) @compileError("table: '" ++ k ++ "' must be a column or expression, e.g. .{ ." ++ k ++ " = u.name }");
        var tmp: orm.Lower = .{};
        const e = F.operand(&.{}, &tmp);
        if (tmp.srcs.len > 0) @compileError("table: '" ++ k ++ "' carries a value; allowed keys must be columns or expressions without parameters");
        out = out ++ &[_]dynamic.Column{.{ .name = k, .e = e, .T = F.ColType }};
    }
    return out;
}

/// 对多导航上 count() 的类型：计算属性写返回类型时用（`pub fn post_count(u: anytype) chain.CountOf(@TypeOf(u.posts()))`），
/// 比 `@TypeOf(u.posts().count())` 好补全
pub fn CountOf(comptime Nav: type) type {
    return Num(CountSrc(Nav));
}

pub const StreamOpts = struct { batch_size: u32 = 1000 };

/// 游标的名字只要在一条连接上不重；全局计数最省事
var cursor_seq: std.atomic.Value(u32) = .init(0);

/// 流式读的迭代器（Query.stream）。Db 不是事务时自己开一个，结束时回滚（只读用）
pub fn Stream(comptime R: type, comptime columns: []const []const u8, comptime Db: type) type {
    const owns = !isTransaction(Db);
    const TxT = if (owns) TxOfExec(Base(Db)) else void;
    const cols = columns;
    return struct {
        arena_state: std.heap.ArenaAllocator,
        db: Db,
        tx: TxT,
        batch: u32,
        name_buf: [24]u8 = undefined,
        name_len: usize = 0,
        rows: []const []const orm.Value = &.{},
        at: usize = 0,
        done: bool = false,

        const Self = @This();

        fn open(db: Db, gpa: std.mem.Allocator, batch: u32, comptime plan: Plan, args: anytype) !Self {
            var self: Self = .{ .arena_state = .init(gpa), .db = db, .tx = undefined, .batch = batch };
            errdefer self.arena_state.deinit();
            if (owns) self.tx = try db.begin();
            errdefer if (owns) self.tx.end();
            const arena = self.arena_state.allocator();
            self.name_len = (try std.mem.print(&self.name_buf, "basalt_cur{d}", .{cursor_seq.fetchAdd(1, .monotonic)})).len;
            const st = try renderTo(plan, db, args, arena);
            const declare = try std.mem.concat(arena, u8, &.{ "DECLARE ", self.name(), " NO SCROLL CURSOR FOR ", st.sql });
            _ = try self.exe().exec(arena, declare, st.params);
            return self;
        }

        fn name(self: *const Self) []const u8 {
            return self.name_buf[0..self.name_len];
        }

        fn exe(self: *Self) if (owns) *TxT else Db {
            return if (owns) &self.tx else self.db;
        }

        /// 下一行；没有了是 null。行里的字符串在下一次 next() 之前有效
        pub fn next(self: *Self) !?R {
            if (self.at == self.rows.len) {
                if (self.done) return null;
                _ = self.arena_state.reset(.retain_capacity);
                const arena = self.arena_state.allocator();
                const fetch = try arena.print("FETCH {d} FROM {s}", .{ self.batch, self.name() });
                self.rows = try self.exe().query(arena, fetch, &.{});
                self.at = 0;
                if (self.rows.len < self.batch) self.done = true;
                if (self.rows.len == 0) return null;
            }
            const row = self.rows[self.at];
            self.at += 1;
            return try decode(R, cols, "", &.{}, row, self.arena_state.allocator());
        }

        /// 关掉游标（自己开的事务直接回滚），放掉内存；读到一半也可以调
        pub fn deinit(self: *Self) void {
            if (owns) {
                self.tx.end();
            } else {
                const arena = self.arena_state.allocator();
                if (arena.print("CLOSE {s}", .{self.name()})) |close| {
                    _ = self.exe().exec(arena, close, &.{}) catch {};
                } else |_| {}
            }
            self.arena_state.deinit();
        }
    };
}

/// 执行器 begin() 得到的事务类型
fn TxOfExec(comptime T: type) type {
    if (!@hasDecl(T, "begin")) @compileError("stream() outside a transaction needs an executor with begin() (the cursor lives in a transaction)");
    const Ret = @typeInfo(@TypeOf(T.begin)).@"fn".return_type.?;
    return @typeInfo(Ret).error_union.payload;
}

// ───────── 原生 SQL ─────────

/// 原生 SQL：`{}` 是参数，个数编译期核对。值按列类型的编码绑定（时刻、布尔、小数 … 和写法生成的一样），
/// 切片展开成一组参数（`IN ({})`，空的是 error.EmptyList），`chain.ident("t_user")` 是加了引号的标识符：
/// `chain.native("SELECT count(*) FROM {} WHERE {} IN ({})", .{ chain.ident("t_user"), chain.ident("name"), names }).rows(&db, arena)`
pub fn native(comptime fmt: []const u8, args: anytype) Native(fmt, @TypeOf(args)) {
    return .{ .args = args };
}

/// 加了引号的标识符（表名、列名），原生 SQL 里用
pub fn ident(name: []const u8) Ident {
    return .{ .name = name };
}

pub const Ident = struct { name: []const u8 };

pub fn Native(comptime fmt: []const u8, comptime A: type) type {
    const parts = comptime blk: {
        var out: []const []const u8 = &.{};
        var rest: []const u8 = fmt;
        while (std.mem.find(u8, rest, "{}")) |i| {
            out = out ++ &[_][]const u8{rest[0..i]};
            rest = rest[i + 2 ..];
        }
        break :blk out ++ &[_][]const u8{rest};
    };
    const n_args = @typeInfo(A).@"struct".field_names.len;
    if (parts.len - 1 != n_args) @compileError(std.fmt.comptimePrint("native: the SQL has {d} {{}} but {d} values are given", .{ parts.len - 1, n_args }));
    return struct {
        args: A,
        const Self = @This();

        /// 渲染成语句和参数（PG 是 $n，MySQL 是 ?）
        pub fn render(self: Self, d: planner.Dialect, arena: std.mem.Allocator) !planner.Statement {
            var out: std.ArrayList(u8) = .empty;
            var params: std.ArrayList(orm.Value) = .empty;
            inline for (@typeInfo(A).@"struct".field_names, 0..) |f, i| {
                try out.appendSlice(arena, parts[i]);
                const v = @field(self.args, f);
                const V = @TypeOf(v);
                if (V == Ident) {
                    const q: u8 = if (d == .mysql) '`' else '"';
                    try out.append(arena, q);
                    for (v.name) |ch| {
                        if (ch == q) try out.append(arena, q);
                        try out.append(arena, ch);
                    }
                    try out.append(arena, q);
                } else if (comptime ElemOf(V) != null) {
                    if (v.len == 0) return error.EmptyList;
                    for (v, 0..) |x, k| {
                        if (k > 0) try out.appendSlice(arena, ", ");
                        try params.append(arena, try orm.types.encode(arena, x));
                        try placeholder(&out, arena, d, params.items.len);
                    }
                } else {
                    try params.append(arena, try orm.types.encode(arena, v));
                    try placeholder(&out, arena, d, params.items.len);
                }
            }
            try out.appendSlice(arena, parts[parts.len - 1]);
            return .{ .sql = out.items, .params = params.items };
        }

        /// 查询，结果是一行行的值（按列的顺序）
        pub fn rows(self: Self, db: anytype, arena: std.mem.Allocator) ![]const []const orm.Value {
            const st = try self.render(dialectOf(@TypeOf(db)), arena);
            return db.query(arena, st.sql, st.params);
        }

        /// 查询，每行按顺序解码成 T 的字段（列数要和字段数一样）
        pub fn toList(self: Self, comptime T: type, db: anytype, arena: std.mem.Allocator) ![]T {
            const raw = try self.rows(db, arena);
            const names = comptime @typeInfo(T).@"struct".field_names;
            const out = try arena.alloc(T, raw.len);
            for (out, raw) |*o, r| {
                if (r.len != names.len) return error.ColumnCountMismatch;
                o.* = try decode(T, names, "", &.{}, r, arena);
            }
            return out;
        }

        /// 写语句，返回改到的行数
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            const st = try self.render(dialectOf(@TypeOf(db)), arena);
            return db.exec(arena, st.sql, st.params);
        }
    };
}

fn placeholder(out: *std.ArrayList(u8), arena: std.mem.Allocator, d: planner.Dialect, n: usize) !void {
    if (d == .mysql) return out.append(arena, '?');
    try out.print(arena, "${d}", .{n});
}

// ───────── 按表单筛选（filterBy） ─────────

pub const FilterOp = enum { eq, ne, gt, ge, lt, le, starts_with, ends_with, contains, in, between };

/// filterBy 的一项：比较方式和列（或几列的元组，任一满足）
pub fn by(comptime op: FilterOp, col: anytype) By(op, @TypeOf(col)) {
    return .{ .col = col };
}

pub fn By(comptime op: FilterOp, comptime C: type) type {
    return struct {
        col: C,
        pub const filter_op = op;
    };
}

/// 实体自己的一列的引用（filterBy 里同名的键用）：类别和 refgen 生成的一样
pub fn RootCol(comptime E: type, comptime f: []const u8) type {
    const T = orm.ColumnType(E, f);
    const U = orm.Unwrap(T);
    const nullable = false;
    return switch (@typeInfo(U)) {
        .int, .float => NumCol("", "", f, T, nullable),
        .@"struct" => if (@hasDecl(U, "numeric") and U.numeric) NumCol("", "", f, T, nullable) else if (@hasDecl(U, "temporal") and U.temporal) TimeCol("", "", f, T, nullable) else if (@hasDecl(U, "searchable") and U.searchable) TextCol("", "", f, T, nullable) else Col("", "", f, T, nullable),
        .pointer => |p| if (p.size == .slice and p.child == u8) TextCol("", "", f, T, nullable) else Col("", "", f, T, nullable),
        else => Col("", "", f, T, nullable),
    };
}

/// spec 一项的比较方式：同名列写的是枚举字面量（匿名结构体里的编译期字段，值在类型里），否则是 chain.by(...)
fn itemOp(comptime Spec: type, comptime k: []const u8) FilterOp {
    const S = @FieldType(Spec, k);
    if (S == @EnumLiteral()) {
        const info = @typeInfo(Spec).@"struct";
        for (info.field_names, info.field_attrs) |n, a| if (std.mem.eql(u8, n, k)) {
            const lit = a.defaultValue(S) orelse @compileError("filterBy: '" ++ k ++ "' must be a comparison known at compile time");
            if (!@hasField(FilterOp, @tagName(lit))) @compileError("filterBy: unknown comparison '" ++ @tagName(lit) ++ "' (eq, ne, gt, ge, lt, le, starts_with, ends_with, contains, in, between)");
            return @field(FilterOp, @tagName(lit));
        };
        unreachable;
    }
    if (@typeInfo(S) == .@"struct" and @hasDecl(S, "filter_op")) return S.filter_op;
    @compileError("filterBy: '" ++ k ++ "' must be a comparison (.starts_with) or chain.by(.ge, column)");
}

/// spec 的一项对应的列（类型）
fn SpecCol(comptime E: type, comptime S: type, comptime k: []const u8) type {
    if (S == @EnumLiteral()) {
        if (!orm.hasColumn(E, k)) @compileError("filterBy: '" ++ k ++ "' is not a column of " ++ @typeName(E) ++ "; write chain.by(op, column)");
        return RootCol(E, k);
    }
    return @FieldType(S, "col");
}

/// 表单里的值拿来比较时的类型：拆掉可空，文字是去掉两端空白的 []const u8
fn Clean(comptime V: type) type {
    const U = orm.Unwrap(V);
    return if (orm.isString(U)) []const u8 else U;
}

fn clean(v: anytype) Clean(@TypeOf(v)) {
    const x = if (@typeInfo(@TypeOf(v)) == .optional) v.? else v;
    if (comptime orm.isString(@TypeOf(x))) return std.mem.trim(u8, x, " \t\r\n");
    return x;
}

/// 表单里没填：null、空串、全空白、空切片
fn isBlankValue(v: anytype) bool {
    const T = @TypeOf(v);
    if (@typeInfo(T) == .optional) return if (v) |x| isBlankValue(x) else true;
    if (comptime orm.isString(T)) return std.mem.trim(u8, v, " \t\r\n").len == 0;
    if (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice) return v.len == 0;
    return false;
}

fn applyOne(comptime op: FilterOp, col: anytype, v: anytype) switch (op) {
    .eq => @TypeOf(col.eq(v)),
    .ne => @TypeOf(col.ne(v)),
    .gt => @TypeOf(col.gt(v)),
    .ge => @TypeOf(col.ge(v)),
    .lt => @TypeOf(col.lt(v)),
    .le => @TypeOf(col.le(v)),
    .starts_with => @TypeOf(col.startsWith(v)),
    .ends_with => @TypeOf(col.endsWith(v)),
    .contains => @TypeOf(col.contains(v)),
    .in => @TypeOf(col.in(v)),
    .between => void,
} {
    return switch (op) {
        .eq => col.eq(v),
        .ne => col.ne(v),
        .gt => col.gt(v),
        .ge => col.ge(v),
        .lt => col.lt(v),
        .le => col.le(v),
        .starts_with => col.startsWith(v),
        .ends_with => col.endsWith(v),
        .contains => col.contains(v),
        .in => col.in(v),
        .between => {},
    };
}

fn FilterParts(comptime op: FilterOp, comptime C: type, comptime V: type) type {
    var types: []const type = &.{};
    for (@typeInfo(C).@"struct".field_names) |i| types = types ++ &[_]type{@TypeOf(applyOne(op, @as(@FieldType(C, i), undefined), @as(V, undefined)))};
    return @Tuple(types);
}

/// 一项的条件类型：一列是比较，几列的元组是 OR
fn FilterResult(comptime op: FilterOp, comptime C: type, comptime V: type) type {
    if (isOperand(C)) return @TypeOf(applyOne(op, @as(C, undefined), @as(V, undefined)));
    return Or(FilterParts(op, C, V));
}

fn applyFilter(comptime op: FilterOp, col: anytype, v: anytype) FilterResult(op, @TypeOf(col), @TypeOf(v)) {
    const C = @TypeOf(col);
    if (comptime isOperand(C)) return applyOne(op, col, v);
    var parts: FilterParts(op, C, @TypeOf(v)) = undefined;
    inline for (@typeInfo(C).@"struct".field_names, 0..) |i, n| parts[n] = applyOne(op, @field(col, i), v);
    return or_(parts);
}

/// 区间的一端（没填是 null）
fn RangeEnd(comptime V: type, comptime i: usize) type {
    return Clean(@FieldType(orm.Unwrap(V), std.fmt.comptimePrint("{d}", .{i})));
}

fn rangeEnd(v: anytype, comptime i: usize) ?RangeEnd(@TypeOf(v), i) {
    const r = if (@typeInfo(@TypeOf(v)) == .optional) (v orelse return null) else v;
    const x = r[i];
    if (isBlankValue(x)) return null;
    return clean(x);
}

fn FilterConds(comptime E: type, comptime Form: type, comptime Spec: type) type {
    var types: []const type = &.{};
    for (@typeInfo(Spec).@"struct".field_names) |k| {
        if (!@hasField(Form, k)) @compileError("filterBy: the form has no field '" ++ k ++ "'");
        const C = SpecCol(E, @FieldType(Spec, k), k);
        const V = @FieldType(Form, k);
        const op = itemOp(Spec, k);
        if (op == .between) {
            const R = orm.Unwrap(V);
            if (@typeInfo(R) != .@"struct" or !@typeInfo(R).@"struct".is_tuple or @typeInfo(R).@"struct".field_names.len != 2) @compileError("filterBy: '" ++ k ++ "' is a range; the form field must be a tuple .{ low, high } (either may be null)");
            types = types ++ &[_]type{ ?FilterResult(.ge, C, RangeEnd(V, 0)), ?FilterResult(.le, C, RangeEnd(V, 1)) };
        } else types = types ++ &[_]type{?FilterResult(op, C, Clean(V))};
    }
    return @Tuple(types);
}

fn filterConds(comptime E: type, form: anytype, spec: anytype) FilterConds(E, @TypeOf(form), @TypeOf(spec)) {
    const Spec = @TypeOf(spec);
    var out: FilterConds(E, @TypeOf(form), Spec) = undefined;
    comptime var n = 0;
    inline for (@typeInfo(Spec).@"struct".field_names) |k| {
        const S = @FieldType(Spec, k);
        const v = @field(form, k);
        const col = if (S == @EnumLiteral()) RootCol(E, k){} else @field(spec, k).col;
        const op = comptime itemOp(Spec, k);
        if (op == .between) {
            out[n] = if (rangeEnd(v, 0)) |lo| applyFilter(.ge, col, lo) else null;
            out[n + 1] = if (rangeEnd(v, 1)) |hi| applyFilter(.le, col, hi) else null;
            n += 2;
        } else {
            out[n] = if (isBlankValue(v)) null else applyFilter(op, col, clean(v));
            n += 1;
        }
    }
    return out;
}

/// variant(.card) 的条件：判别列 = 这个子类型
fn variantCond(comptime E: type, comptime tag: orm.VariantTag(E)) Cmp(.eq, Basic(ColSrc("", "", E.variants.tag, @FieldType(E, E.variants.tag), false)), @FieldType(E, E.variants.tag)) {
    return .{ .l = .{}, .r = @field(@FieldType(E, E.variants.tag), @tagName(tag)) };
}

/// 只要一种子类型的查询：结果是这种子类型的行（要的列是 NULL 时 error.InvalidVariant）
pub fn VariantQuery(comptime E: type, comptime Q: type, comptime tag: orm.VariantTag(E)) type {
    return struct {
        q: Q,
        pub const Row = @FieldType(orm.VariantRow(E), @tagName(tag));

        pub fn toList(self: @This(), db: anytype, arena: std.mem.Allocator) ![]Row {
            const rows = try self.q.toList(db, arena);
            const out = try arena.alloc(Row, rows.len);
            for (out, rows) |*o, r| o.* = @field(try orm.toVariant(E, r), @tagName(tag));
            return out;
        }

        pub fn first(self: @This(), db: anytype, arena: std.mem.Allocator) !?Row {
            const r = try self.q.first(db, arena) orelse return null;
            return @field(try orm.toVariant(E, r), @tagName(tag));
        }

        pub fn count(self: @This(), db: anytype, arena: std.mem.Allocator) !i64 {
            return self.q.count(db, arena);
        }
    };
}

/// 结果列名里的 `__` 换成点：表格请求、sortBy 的键（`address__city` → `address.city`）
fn dotted(comptime name: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        var i: usize = 0;
        while (i < name.len) : (i += 1) {
            if (i + 1 < name.len and name[i] == '_' and name[i + 1] == '_') {
                out = out ++ ".";
                i += 1;
            } else out = out ++ name[i .. i + 1];
        }
        return out;
    }
}

fn concat(arena: std.mem.Allocator, comptime T: type, a: []const T, b: []const T) ![]const T {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    const out = try arena.alloc(T, a.len + b.len);
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

/// 运行期规划的参数值：前端的 + 请求拼出来的 + 规划器要的上下文字段（按名字在运行期找）
fn runtimeValues(arena: std.mem.Allocator, base: []const orm.Value, extra: []const orm.Value, names: []const []const u8, ctx: anytype, diag: *Diag) ![]const orm.Value {
    const out = try arena.alloc(orm.Value, base.len + extra.len + names.len);
    @memcpy(out[0..base.len], base);
    @memcpy(out[base.len..][0..extra.len], extra);
    for (names, out[base.len + extra.len ..]) |name, *v| v.* = try ctxByName(arena, ctx, name) orelse {
        diag.* = .{};
        diag.pieces[0] = "the executor has no context field '";
        diag.pieces[1] = name;
        diag.pieces[2] = "'";
        diag.len = 3;
        return error.InvalidQuery;
    };
    return out;
}

fn ctxByName(arena: std.mem.Allocator, ctx: anytype, name: []const u8) !?orm.Value {
    inline for (@typeInfo(@TypeOf(ctx)).@"struct".field_names) |f| if (std.mem.eql(u8, f, name)) return try orm.types.encode(arena, @field(ctx, f));
    return null;
}

/// 查询的开关：关掉的过滤条件（without）、行锁的种类（forUpdate …）、动态排序的候选（sortBy 的 keys 的类型，void 是没有）、
/// 每组前 n 条（perGroup 的参数类型，void 是没有）、递归取下级 / 上级（descendantsOf / ancestorsOf）、
/// DISTINCT / DISTINCT ON（键的元组类型）、ROLLUP / CUBE、优化器提示
const QueryOpts = struct {
    filters: orm.Filters = .{},
    /// 调过 limit / offset（当子查询时才写 LIMIT / OFFSET，fillMany 的查询不许有）
    limited: bool = false,
    lock: orm.SelectSpec.Lock = .none,
    sort: type = void,
    group: type = void,
    tree: TreeDir = .none,
    tree_self: bool = false,
    distinct: bool = false,
    distinct_on: type = void,
    group_mode: orm.SelectSpec.GroupMode = .plain,
    hint: []const u8 = "",
    /// 根表是子查询：AsTable(Q) / UnionOf(A, B, all)（值在字段 src）
    source: type = void,
    /// with(...) 的 CTE：`struct { 前面的, CteOf(Q, step) }` 叠起来（值在字段 cte）
    ctes: type = void,
};

// ── 派生表、UNION、CTE（dsl.md 第 9 节）──
//
// 行类型是实体模块里的派生实体（`pub const derived = "名字";`），refgen 给它生成列的引用：外层的条件、排序、select
// 和普通的实体一样写，都能补全。

/// asTable 的子查询
fn AsTable(comptime Q: type) type {
    return struct {
        q: Q,
        fn sourceSpec(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.SelectSpec {
            return Q.subquerySpec(deeper(src, &.{"q"}), lw);
        }
    };
}

/// UNION / UNION ALL：两边选同一个结果类型（列按它的字段对齐），成员不带 orderBy / limit。
/// A 本身就是一个 UNION（接着并）时展平：`A UNION ALL B UNION ALL C`
fn UnionOf(comptime A: type, comptime B: type, comptime all: bool) type {
    const what = if (all) "unionAll" else "union_";
    if (@typeInfo(B) != .@"struct" or !@hasDecl(B, "Row") or !@hasDecl(B, "subquerySpec")) @compileError(what ++ "(q): q must be a query, e.g. chain.from(User).select(Row, .{…})");
    if (B.Row != A.Row) @compileError(what ++ ": both queries must select the same result type (" ++ @typeName(A.Row) ++ " vs " ++ @typeName(B.Row) ++ "); the columns line up by its fields");
    if (A.ordered or B.ordered) @compileError(what ++ ": a member query cannot have orderBy / limit / offset; order or page the union itself, or wrap the member with asTable() first");
    return struct {
        a: A,
        b: B,
        fn sourceSpec(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.SelectSpec {
            var spec = if (A.pure_source) A.Src.sourceSpec(deeper(src, &.{ "a", "src" }), lw) else A.subquerySpec(deeper(src, &.{"a"}), lw);
            spec.unions = spec.unions ++ &[_]orm.SelectSpec.SetOp{.{ .all = all, .q = orm.box(orm.SelectSpec, B.subquerySpec(deeper(src, &.{"b"}), lw)) }};
            return spec;
        }
    };
}

/// with(q) / withRecursive(q, step) 的一个 CTE：名字和列来自 q 选的派生实体。
/// q、step 自己的 with(...) 提到外面来，排在它前面（同名的只留一个）
fn CteOf(comptime Q: type, comptime S: type) type {
    const what = if (S == void) "with" else "withRecursive";
    if (@typeInfo(Q) != .@"struct" or !@hasDecl(Q, "Row") or !@hasDecl(Q, "subquerySpec")) @compileError(what ++ "(q): q must be a query that selects a derived entity");
    if (!orm.isDerived(Q.Row)) @compileError(what ++ "(q): q selects " ++ @typeName(Q.Row) ++ ", which is not a derived entity; declare the row type in the schema module with `pub const derived = \"name\";` (the CTE's name) and run zig build gen-refs");
    if (S != void) {
        if (@typeInfo(S) != .@"struct" or !@hasDecl(S, "Row") or !@hasDecl(S, "subquerySpec")) @compileError("withRecursive(q, step): step must be a query");
        if (S.Row != Q.Row) @compileError("withRecursive: the step query must select " ++ @typeName(Q.Row) ++ " like the first one (it selects " ++ @typeName(S.Row) ++ ")");
        if (S.Root != Q.Row) @compileError("withRecursive: the step query must read from the CTE itself: chain.from(" ++ @typeName(Q.Row) ++ ").where(…).select(…)");
    }
    return struct {
        q: Q,
        step: S,
        fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.SelectSpec.Cte {
            var spec = Q.subquerySpec(deeper(src, &.{"q"}), lw);
            var hoisted = spec.ctes;
            spec.ctes = &.{};
            var step: ?*const orm.SelectSpec = null;
            if (S != void) {
                var s = S.subquerySpec(deeper(src, &.{"step"}), lw);
                hoisted = mergeCtes(hoisted, s.ctes);
                s.ctes = &.{};
                step = orm.box(orm.SelectSpec, s);
            }
            return mergeCtes(hoisted, &.{.{ .name = orm.tableOf(Q.Row).name, .columns = orm.columnFields(Q.Row), .q = orm.box(orm.SelectSpec, spec), .step = step }});
        }
    };
}

/// with(...) 叠起来的 CTE 展平成列表
fn lowerCtes(comptime C: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.SelectSpec.Cte {
    if (C == Empty) return &.{};
    return mergeCtes(lowerCtes(@FieldType(C, "0"), deeper(src, &.{"0"}), lw), @FieldType(C, "1").lower(deeper(src, &.{"1"}), lw));
}

/// 接上 b 里还没有的（按名字）
fn mergeCtes(comptime a: []const orm.SelectSpec.Cte, comptime b: []const orm.SelectSpec.Cte) []const orm.SelectSpec.Cte {
    var out = a;
    for (b) |c| {
        const seen = for (out) |x| {
            if (std.mem.eql(u8, x.name, c.name)) break true;
        } else false;
        if (!seen) out = out ++ &[_]orm.SelectSpec.Cte{c};
    }
    return out;
}

/// 派生表的 join：`.leftJoin(s.of(q), .{ s.user_id.eq(u.id) })`，s 是派生实体带别名的引用（`refs.post_stats.as("s")`），
/// q 选出这个派生实体
pub fn SubRef(comptime Ref: type, comptime Q: type) type {
    if (@typeInfo(Q) != .@"struct" or !@hasDecl(Q, "Row") or !@hasDecl(Q, "subquerySpec")) @compileError("s.of(q): q must be a query that selects " ++ @typeName(Ref.Entity));
    if (Q.Row != Ref.Entity) @compileError("s.of(q): q selects " ++ @typeName(Q.Row) ++ " but s is a reference to " ++ @typeName(Ref.Entity));
    return struct {
        q: Q,
        pub const Entity = Ref.Entity;
        pub const RefType = Ref;
        pub const sub_query = Q;
    };
}

/// 派生表的条件穿透：外层根表上的条件换成子查询里对应的表达式，放进子查询的 WHERE（先过滤，子查询少出行）。
/// 子查询有聚合 / 窗口 / 分组 / 分页 / DISTINCT / UNION 时一条都不推（先过滤会改变结果，如 ROW_NUMBER 的编号）；
/// 可选条件、用到别的表或子查询的条件留在外层
fn pushDown(comptime inner: orm.SelectSpec, comptime conds: []const orm.Expr) struct { inner: orm.SelectSpec, outer: []const orm.Expr } {
    const blocked = inner.group_by.len > 0 or inner.having.len > 0 or inner.limit != null or inner.offset != null or inner.distinct or
        inner.distinct_on.len > 0 or inner.per_group != null or inner.unions.len > 0 or inner.sorts.len > 0;
    if (blocked) return .{ .inner = inner, .outer = conds };
    if (inner.columns) |cols| for (cols) |c| if (subst(c.e, null) == null) return .{ .inner = inner, .outer = conds };
    var out = inner;
    var outer: []const orm.Expr = &.{};
    for (conds) |e| {
        if (e != .optional) if (subst(e, inner.columns orelse &.{})) |x| {
            out.where = out.where ++ &[_]orm.Expr{x};
            continue;
        };
        outer = outer ++ &[_]orm.Expr{e};
    }
    return .{ .inner = out, .outer = outer };
}

/// 把根表的列换成 cols 里同名的表达式（cols 是 null 时不换，只看能不能换）；有换不了的（别的表、导航、子查询、聚合、窗口）是 null。
/// cols 是空切片：子查询没写 select，列就是它根表的同名列
fn subst(comptime e: orm.Expr, comptime cols: ?[]const orm.Column) ?orm.Expr {
    const B = struct {
        fn one(comptime x: orm.Expr, comptime cs: ?[]const orm.Column) ?*const orm.Expr {
            return orm.box(orm.Expr, subst(x, cs) orelse return null);
        }
        fn many(comptime xs: []const orm.Expr, comptime cs: ?[]const orm.Column) ?[]const orm.Expr {
            var out: []const orm.Expr = &.{};
            for (xs) |x| out = out ++ &[_]orm.Expr{subst(x, cs) orelse return null};
            return out;
        }
    };
    return switch (e) {
        .col => |r| blk: {
            const cs = cols orelse break :blk e;
            if (r.scope.len != 0 or r.path.len != 0) break :blk null;
            if (cs.len == 0) break :blk e;
            for (cs) |c| if (std.mem.eql(u8, c.as, r.field)) break :blk c.e;
            break :blk null;
        },
        .param, .lit, .ctx => e,
        .cmp => |x| .{ .cmp = .{ .op = x.op, .l = B.one(x.l.*, cols) orelse return null, .r = B.one(x.r.*, cols) orelse return null } },
        .arith => |x| .{ .arith = .{ .op = x.op, .l = B.one(x.l.*, cols) orelse return null, .r = B.one(x.r.*, cols) orelse return null } },
        .all => |xs| .{ .all = B.many(xs, cols) orelse return null },
        .any => |xs| .{ .any = B.many(xs, cols) orelse return null },
        .not => |x| .{ .not = B.one(x.*, cols) orelse return null },
        .is_null => |x| .{ .is_null = .{ .e = B.one(x.e.*, cols) orelse return null, .negated = x.negated } },
        .in_list => |x| .{ .in_list = .{ .e = B.one(x.e.*, cols) orelse return null, .items = B.many(x.items, cols) orelse return null, .negated = x.negated } },
        .between => |x| .{ .between = .{ .e = B.one(x.e.*, cols) orelse return null, .lo = B.one(x.lo.*, cols) orelse return null, .hi = B.one(x.hi.*, cols) orelse return null } },
        .func => |x| .{ .func = .{ .name = x.name, .args = B.many(x.args, cols) orelse return null } },
        .sql => |x| if (x.kind != .plain) null else .{ .sql = .{ .parts = x.parts, .args = B.many(x.args, cols) orelse return null } },
        else => null,
    };
}

/// 读派生实体的地方（根表、join）要有它的行：asTable / union_ / s.of(q) 给的子查询，或者前面 with(...) 的 CTE。
/// CTE 只能读在它前面的 CTE（递归的一步还能读自己）
fn checkDerived(comptime spec: orm.SelectSpec) void {
    checkReads(spec, &.{}, "", "");
}

fn checkReads(comptime q: orm.SelectSpec, comptime outer: []const orm.SelectSpec.Cte, comptime self_name: []const u8, comptime in_cte: []const u8) void {
    for (q.ctes, 0..) |c, i| {
        checkReads(c.q.*, outer ++ q.ctes[0..i], "", c.name);
        if (c.step) |s| checkReads(s.*, outer ++ q.ctes[0..i], c.name, c.name);
    }
    const defined = outer ++ q.ctes;
    if (q.source) |s| checkReads(s.*, defined, self_name, in_cte) else needRows(q.table, defined, self_name, in_cte);
    for (q.unions) |x| checkReads(x.q.*, defined, self_name, in_cte);
    for (q.joins) |j| if (j.source) |s| checkReads(s.*, defined, self_name, in_cte) else needRows(j.table, defined, self_name, in_cte);
}

fn needRows(comptime t: *const orm.Table, comptime defined: []const orm.SelectSpec.Cte, comptime self_name: []const u8, comptime in_cte: []const u8) void {
    if (!t.derived or std.mem.eql(u8, t.name, self_name)) return;
    for (defined) |c| if (std.mem.eql(u8, c.name, t.name)) return;
    if (in_cte.len > 0) @compileError("CTE '" ++ in_cte ++ "' reads " ++ t.entity ++ " ('" ++ t.name ++ "'), which is not defined before it: add .with(q) for it first (or on that CTE's own query)");
    @compileError(t.entity ++ " is a derived entity with no rows here: give its query with .with(q) (a CTE named '" ++ t.name ++ "'), use q.asTable(), or join it as s.of(q)");
}

const TreeDir = enum { none, descendants, ancestors };

/// perGroup 的参数：分组的列、组内的顺序、每组几条
fn PerGroup(comptime P: type, comptime O: type) type {
    return struct {
        p: P,
        o: O,
        n: u32,
        pub const Part = P;
        pub const Ord = O;
    };
}

/// 树形的实体：`pub const tree = .{ .parent = .parent_id };`（指向父节点的列），主键要是一列
fn treeParent(comptime E: type) []const u8 {
    if (!@hasDecl(E, "tree")) @compileError(@typeName(E) ++ " is not a tree; declare `pub const tree = .{ .parent = .parent_id };` (the column pointing at the parent row)");
    const parent = @tagName(E.tree.parent);
    if (!@hasField(E, parent)) @compileError(@typeName(E) ++ ".tree.parent: no field '" ++ parent ++ "'");
    if (keyOf(E).len != 1) @compileError(@typeName(E) ++ ": descendantsOf / ancestorsOf need a single-column primary key");
    return parent;
}

/// 递归的起点和深度
fn TreeArgs(comptime E: type) type {
    return struct { start: orm.Unwrap(@FieldType(E, keyOf(E)[0])), max_depth: u32 };
}

/// `.self = true`：结果里含起点自己（要写成字面量，编译期决定 SQL）
fn treeSelf(comptime O: type) bool {
    const info = @typeInfo(O).@"struct";
    for (info.field_names, info.field_types, info.field_attrs) |name, T, attrs| if (std.mem.eql(u8, name, "self")) {
        if (T != bool or !attrs.@"comptime") @compileError("descendantsOf / ancestorsOf: .self must be a literal true or false");
        return attrs.defaultValue(bool).?;
    };
    return false;
}

fn treeQuery(comptime E: type, comptime dir: TreeDir, start: anytype, options: anytype) Query(E, E, Empty, Empty, void, Empty, Empty, Empty, .{ .tree = dir, .tree_self = treeSelf(@TypeOf(options)) }) {
    _ = comptime treeParent(E);
    return .{ .w = .{}, .o = .{}, .m = {}, .g = .{}, .h = .{}, .j = .{}, .tree_args = .{
        .start = start,
        .max_depth = if (@hasField(@TypeOf(options), "max_depth")) options.max_depth else 100,
    } };
}

/// 递归取下级：start 的子节点、子节点的子节点……（默认不含 start 自己，`.self = true` 时含），
/// 最多 max_depth 层（`.{ .max_depth = 3 }`，默认 100，有环也会停）。
/// 实体上声明 `pub const tree = .{ .parent = .parent_id };`。返回普通的查询，能接 where / select / orderBy / toList / count；
/// 租户、软删除在递归里也生效（走不到别的租户、删掉的节点下面）
pub fn descendantsOf(comptime E: type, start: anytype, options: anytype) Query(E, E, Empty, Empty, void, Empty, Empty, Empty, .{ .tree = .descendants, .tree_self = treeSelf(@TypeOf(options)) }) {
    return treeQuery(E, .descendants, start, options);
}

/// 递归取上级：start 的父节点、祖父节点……直到根（默认不含 start 自己，`.self = true` 时含），其余同 descendantsOf
pub fn ancestorsOf(comptime E: type, start: anytype, options: anytype) Query(E, E, Empty, Empty, void, Empty, Empty, Empty, .{ .tree = .ancestors, .tree_self = treeSelf(@TypeOf(options)) }) {
    return treeQuery(E, .ancestors, start, options);
}

fn withOpts(comptime o: QueryOpts, comptime changes: anytype) QueryOpts {
    var out = o;
    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |f| @field(out, f) = @field(changes, f);
    return out;
}

/// sortBy 的候选：`.all` 是结果里所有标量字段（有 select 时按列名排，没有时是实体的列），结构体是自己列的键 → 列或表达式
fn sortCandidates(comptime E: type, comptime S: type, comptime columns: ?[]const orm.Column) struct { names: []const []const u8, exprs: []const orm.Expr } {
    var names: []const []const u8 = &.{};
    var exprs: []const orm.Expr = &.{};
    if (S == @EnumLiteral()) {
        if (columns) |cols| {
            // 嵌套对象、值对象的列（company__name）的键写成 company.name；可空对象的标记（__n_）、父键（__k_）不算
            for (cols) |c| if (!std.mem.startsWith(u8, c.as, "__")) {
                names = names ++ &[_][]const u8{dotted(c.as)};
                exprs = exprs ++ &[_]orm.Expr{.{ .lit = c.as }};
            };
        } else for (orm.columnFields(E)) |f| {
            names = names ++ &[_][]const u8{dotted(f)};
            exprs = exprs ++ &[_]orm.Expr{orm.col("", "", f)};
        }
    } else for (@typeInfo(S).@"struct".field_names) |k| {
        const F = @FieldType(S, k);
        if (!isOperand(F)) @compileError("sortBy: '" ++ k ++ "' must be a column or expression, e.g. .{ ." ++ k ++ " = u.name }");
        var tmp: orm.Lower = .{};
        const e = F.operand(&.{}, &tmp);
        if (tmp.srcs.len > 0) @compileError("sortBy: '" ++ k ++ "' carries a value; sort candidates must be columns or expressions without parameters");
        names = names ++ &[_][]const u8{k};
        exprs = exprs ++ &[_]orm.Expr{e};
    }
    if (names.len > planner.max_sort_choices) @compileError("sortBy takes at most 126 candidates");
    return .{ .names = names, .exprs = exprs };
}

pub fn from(comptime E: type) Query(E, E, Empty, Empty, void, Empty, Empty, Empty, .{}) {
    return .{ .w = .{}, .o = .{}, .m = {}, .g = .{}, .h = .{}, .j = .{} };
}

/// 分页的结果：声明的泛型结构体，ZLS 顺着 R 补全 `page.rows[0].`
pub fn Page(comptime T: type) type {
    return struct {
        rows: []T,
        /// 不分页时的总行数
        total: i64,
        /// 第几页（从 1 起）
        page: u32,
        size: u32,
    };
}

/// 查询构建器：每一步返回新的类型，条件、排序、映射、分组的结构在类型里，值（参数）在字段里。
/// 不可变：`const base = from(User).where(…)` 以后可以分别接不同的 select / limit。
/// R 是结果行：没写 select 时是实体本身，写了是 select 给的类型。它直接是类型参数（不是编译期算出来的），
/// ZLS 顺着 `toList` 的返回类型就能补全结果的字段。J：显式 join。opts：关掉的过滤条件、FOR UPDATE。
/// limit / offset 是运行期的可空值：null 就不写（toPage 用它们分页）。
pub fn Query(
    comptime E: type,
    comptime R: type,
    comptime W: type,
    comptime O: type,
    comptime M: type,
    comptime G: type,
    comptime H: type,
    comptime J: type,
    comptime opts: QueryOpts,
) type {
    return struct {
        w: W,
        o: O,
        m: M,
        g: G,
        h: H,
        j: J,
        lim: ?u32 = null,
        off: ?u32 = null,
        /// sortBy 选中的键（planner.sortCode 打包）
        sort: ?i64 = null,
        /// perGroup 的参数
        grp: Group = if (opts.group == void) {} else undefined,
        /// descendantsOf / ancestorsOf 的起点和深度
        tree_args: TreeField = if (opts.tree == .none) {} else undefined,
        /// distinctOn 的键
        don: DistinctOn = if (opts.distinct_on == void) {} else undefined,
        /// 根表是子查询时的子查询（asTable / union_）
        src: Src = if (opts.source == void) {} else undefined,
        /// with(...) 的 CTE
        cte: Ctes = if (opts.ctes == void) {} else undefined,

        const Self = @This();
        const Src = opts.source;
        const Ctes = opts.ctes;
        /// 根实体（withRecursive 查递归的一步读的是不是 CTE 自己）
        pub const Root = E;
        /// 带 orderBy / limit / offset（不能直接当 UNION 的成员）
        const ordered = O != Empty or opts.limited;
        /// 只是一个子查询、什么都没加（接着 union 时展平）
        const pure_source = opts.source != void and W == Empty and O == Empty and M == void and G == Empty and H == Empty and J == Empty and
            !opts.limited and opts.ctes == void and opts.group == void and !opts.distinct and opts.distinct_on == void;
        const DistinctOn = if (opts.distinct_on == void) void else opts.distinct_on;
        const Group = if (opts.group == void) void else opts.group;
        const TreeField = if (opts.tree == .none) void else TreeArgs(E);
        pub const Row = R;

        /// 主查询和 count / exists 共用的部分，按同样的顺序降：参数序号一致（table 用主查询的参数值执行 count 的模板）。
        /// pre：这个查询的值在参数值里的路径（作为子查询、fillMany 的查询时不是根）
        fn lowerCommon(comptime pre: []const []const u8, comptime lw: *orm.Lower, comptime spec: *orm.SelectSpec) void {
            if (opts.source != void) spec.source = orm.box(orm.SelectSpec, Src.sourceSpec(deeper(pre, &.{"src"}), lw));
            if (opts.ctes != void) spec.ctes = lowerCtes(Ctes, deeper(pre, &.{"cte"}), lw);
            spec.joins = lowerJoins(J, deeper(pre, &.{"j"}), lw);
            spec.where = lowerAll(W, deeper(pre, &.{"w"}), lw);
            if (opts.source != void) {
                const pd = pushDown(spec.source.?.*, spec.where);
                spec.source = orm.box(orm.SelectSpec, pd.inner);
                spec.where = pd.outer;
            }
            if (opts.tree != .none) spec.tree = .{
                .dir = if (opts.tree == .descendants) .descendants else .ancestors,
                .key = keyOf(E)[0],
                .parent = treeParent(E),
                .start = lw.param(deeper(pre, &.{ "tree_args", "start" })),
                .max_depth = lw.param(deeper(pre, &.{ "tree_args", "max_depth" })),
                .self = opts.tree_self,
            };
            if (opts.group != void) spec.per_group = .{
                .partition = lowerOperands(opts.group.Part, deeper(pre, &.{ "grp", "p" }), lw),
                .order = lowerOrder(opts.group.Ord, deeper(pre, &.{ "grp", "o" }), lw),
                .limit = lw.param(deeper(pre, &.{ "grp", "n" })),
            };
            spec.group_by = lowerOperands(G, deeper(pre, &.{"g"}), lw);
            spec.group_mode = opts.group_mode;
            spec.having = lowerAll(H, deeper(pre, &.{"h"}), lw);
        }

        const Lowered = struct { spec: orm.SelectSpec, includes: []const IncludeInfo, sort_keys: []const []const u8 };
        const Use = enum { top, nested, fill };

        /// 降成 IR。top：顶层的查询；nested：in(子查询) / 标量子查询（只选一列，没有 toList）；
        /// fill：fillMany / fillOne 的第二条查询（键成批地查，不能分页）
        fn lowerSpec(comptime pre: []const []const u8, comptime lw: *orm.Lower, comptime usage: Use) Lowered {
            var spec: orm.SelectSpec = .{ .table = orm.tableOf(E), .filters = opts.filters, .lock = opts.lock, .distinct = opts.distinct, .hint = opts.hint };
            lowerCommon(pre, lw, &spec);
            spec.order_by = lowerOrder(O, deeper(pre, &.{"o"}), lw);
            // DISTINCT ON 的键要排在 ORDER BY 最前面（PG 的规定）：每组留下的是按之后的顺序排在最前的那行
            if (opts.distinct_on != void) {
                spec.distinct_on = lowerOperands(opts.distinct_on, deeper(pre, &.{"don"}), lw);
                var keys: []const orm.Order = &.{};
                for (spec.distinct_on) |e| keys = keys ++ &[_]orm.Order{.{ .e = e }};
                spec.order_by = keys ++ spec.order_by;
            }
            var includes: []const IncludeInfo = &.{};
            if (M != void) {
                const shape = lowerDto(R, M, E, "", "", "", deeper(pre, &.{"m"}), nullScopes(spec.joins), lw);
                checkGrouped(shape.columns, spec.group_by);
                spec.columns = shape.columns;
                includes = shape.includes;
            }
            if (usage == .nested and includes.len > 0) @compileError("a subquery cannot have toList / first / fillMany fields");
            if (usage != .top and opts.sort != void) @compileError("sortBy is not supported on a subquery or a fillMany / fillOne query");
            if (usage == .fill and opts.limited) @compileError("fillMany / fillOne: the query cannot use limit / offset (the keys are fetched in one batch)");
            switch (usage) {
                .top => {
                    spec.limit = optionalParam(deeper(pre, &.{"lim"}), lw);
                    spec.offset = optionalParam(deeper(pre, &.{"off"}), lw);
                },
                // 子查询里没法按值决定写不写：写了 limit / offset 的查询才写，值是 null 时 PG 当成不限 / 0
                .nested => if (opts.limited) {
                    spec.limit = lw.param(deeper(pre, &.{"lim"}));
                    spec.offset = lw.param(deeper(pre, &.{"off"}));
                },
                .fill => {},
            }
            var sort_keys: []const []const u8 = &.{};
            if (opts.sort != void) {
                const cands = sortCandidates(E, opts.sort, if (M != void) spec.columns else null);
                spec.sorts = cands.exprs;
                spec.sort_param = lw.param(deeper(pre, &.{"sort"})).param;
                sort_keys = cands.names;
            }
            return .{ .spec = spec, .includes = includes, .sort_keys = sort_keys };
        }

        const plan: Plan = blk: {
            var lw: orm.Lower = .{};
            const low = lowerSpec(&.{}, &lw, .top);
            checkDerived(low.spec);
            break :blk .{ .spec = low.spec, .srcs = lw.srcs, .includes = low.includes, .sort_keys = low.sort_keys };
        };

        /// 只选一列的查询能当子查询用：`u.id.in(q)`、`p.amount.gt(avg_q)`（标量）、select 里的一列
        pub const ColType = if (single_column) |T| T else @compileError("a subquery must select exactly one column: select(struct { x: T }, .{ .x = … })");
        const single_column: ?type = if (M != void and @typeInfo(R) == .@"struct" and @typeInfo(R).@"struct".field_names.len == 1) @typeInfo(R).@"struct".field_types[0] else null;

        /// 作为子查询时的 IR（src 是这个查询的值在参数值里的路径）
        pub fn nestedSpec(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.SelectSpec {
            _ = ColType;
            return lowerSpec(src, lw, .nested).spec;
        }

        /// 作为 INSERT … SELECT 的查询（列可以是好几列）
        pub fn subquerySpec(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.SelectSpec {
            return lowerSpec(src, lw, .nested).spec;
        }

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return .{ .scalar_sub = orm.box(orm.SelectSpec, nestedSpec(src, lw)) };
        }
        /// count() / exists()：同样的条件，不要排序、分页和 include
        const count_plan = scalarPlan(.count);
        const exists_plan = scalarPlan(.exists);

        /// 分组查询、perGroup 的 count 数里层查询的行数（`SELECT COUNT(*) FROM (…) t_g`）；exists 不管 perGroup（每组至少一条）
        fn scalarPlan(comptime kind: enum { count, exists }) Plan {
            if (kind == .count and (opts.distinct or opts.distinct_on != void)) @compileError("count() / toPage on a distinct() query is not supported yet");
            var lw: orm.Lower = .{};
            var spec: orm.SelectSpec = .{ .table = orm.tableOf(E), .filters = opts.filters };
            lowerCommon(&.{}, &lw, &spec);
            if (kind == .count) {
                spec.count_rows = spec.group_by.len > 0 or spec.per_group != null;
                spec.columns = &.{.{ .e = .{ .lit = if (spec.count_rows) "1" else "COUNT(*)" }, .as = "v" }};
            } else {
                spec.per_group = null;
                spec.columns = &.{.{ .e = .{ .lit = "1" }, .as = "v" }};
                spec.limit = .{ .lit = "1" };
            }
            return .{ .spec = spec, .srcs = lw.srcs };
        }

        /// 拷一份、换掉给出的字段，变成类型 Q
        fn rebuild(self: Self, comptime Q: type, over: anytype) Q {
            var out: Q = undefined;
            inline for (.{ "w", "o", "m", "g", "h", "j", "lim", "off", "sort", "grp", "tree_args", "don", "src", "cte" }) |f| {
                @field(out, f) = if (@hasField(@TypeOf(over), f)) @field(over, f) else @field(self, f);
            }
            return out;
        }

        /// 显式 join：`const p = refs.post.as("p");` 再 `.innerJoin(p, .{p.user_id.eq(u.id)})`，之后 p 的列和导航到处能用
        pub fn innerJoin(self: Self, r: anytype, on: anytype) Query(E, R, W, O, M, G, H, struct { J, Join(.inner, @TypeOf(r), @TypeOf(on)) }, opts) {
            const X = Join(.inner, @TypeOf(r), @TypeOf(on));
            return self.rebuild(Query(E, R, W, O, M, G, H, struct { J, X }, opts), .{ .j = .{ self.j, X{ .r = r, .on = on } } });
        }

        /// LEFT JOIN：select 里用到这张表的列的字段要声明成可空（编译期检查）
        pub fn leftJoin(self: Self, r: anytype, on: anytype) Query(E, R, W, O, M, G, H, struct { J, Join(.left, @TypeOf(r), @TypeOf(on)) }, opts) {
            const X = Join(.left, @TypeOf(r), @TypeOf(on));
            return self.rebuild(Query(E, R, W, O, M, G, H, struct { J, X }, opts), .{ .j = .{ self.j, X{ .r = r, .on = on } } });
        }

        /// RIGHT JOIN：新表的行都留下，之前的表（含根表）都可能是 NULL（select 里用到它们的字段要声明成可空）；
        /// 根表的过滤条件（租户、软删除）移进这个 ON，留在 WHERE 会把只有右表的行滤掉
        pub fn rightJoin(self: Self, r: anytype, on: anytype) Query(E, R, W, O, M, G, H, struct { J, Join(.right, @TypeOf(r), @TypeOf(on)) }, opts) {
            const X = Join(.right, @TypeOf(r), @TypeOf(on));
            return self.rebuild(Query(E, R, W, O, M, G, H, struct { J, X }, opts), .{ .j = .{ self.j, X{ .r = r, .on = on } } });
        }

        /// CROSS JOIN：每一对，条件写在 where 里
        pub fn crossJoin(self: Self, r: anytype) Query(E, R, W, O, M, G, H, struct { J, Join(.cross, @TypeOf(r), Empty) }, opts) {
            const X = Join(.cross, @TypeOf(r), Empty);
            return self.rebuild(Query(E, R, W, O, M, G, H, struct { J, X }, opts), .{ .j = .{ self.j, X{ .r = r, .on = .{} } } });
        }

        /// 只在最近 join 的那张表上关掉一个过滤条件：`.leftJoin(o, .{…}).joinWithout(.soft_delete)`
        pub fn joinWithout(self: Self, comptime f: orm.Filter) Query(E, R, W, O, M, G, H, LastJoinOff(J, f), opts) {
            const Y = @FieldType(LastJoinOff(J, f), "1");
            return self.rebuild(Query(E, R, W, O, M, G, H, LastJoinOff(J, f), opts), .{ .j = .{ self.j[0], Y{ .r = self.j[1].r, .on = self.j[1].on } } });
        }

        /// 按键填充（不用声明关系）：select 里写 `.posts = posts_q.fillMany(p.user_id, u.id)`，字段声明成 `[]const 这个查询的行`。
        /// 一批父键查一次（`key = ANY(父键)`），查询里的 toList 照常；不能带 limit / offset（对应 easy-query 的 fillMany）
        pub fn fillMany(self: Self, key: anytype, outer: anytype) Fill(Self, @TypeOf(key), @TypeOf(outer), false) {
            return .{ .q = self, .key = key, .outer = outer };
        }

        /// 同 fillMany，每个父项一行：字段声明成 `?这个查询的行`（没有时是 null）
        pub fn fillOne(self: Self, key: anytype, outer: anytype) Fill(Self, @TypeOf(key), @TypeOf(outer), true) {
            return .{ .q = self, .key = key, .outer = outer };
        }

        /// 按输入的表单筛选：spec 的每一项对应表单的一个字段——同名的列直接写比较方式（`.title = .starts_with`），
        /// 别的写 `chain.by(.ge, p.amount)`，几列任一满足 `chain.by(.contains, .{ p.title, p.user().name })`。
        /// 表单里没填的（null、空串、全空白、空切片）不加条件；区间（.between）是两端的元组，空的一端不限
        pub fn filterBy(self: Self, form: anytype, spec: anytype) Query(E, R, struct { W, FilterConds(E, @TypeOf(form), @TypeOf(spec)) }, O, M, G, H, J, opts) {
            return self.where(filterConds(E, form, spec));
        }

        /// 条件（AND）；多次调用叠加。元素是 `?条件` 时，值为 null 就不加这一条
        pub fn where(self: Self, conds: anytype) Query(E, R, struct { W, @TypeOf(conds) }, O, M, G, H, J, opts) {
            return self.rebuild(Query(E, R, struct { W, @TypeOf(conds) }, O, M, G, H, J, opts), .{ .w = .{ self.w, conds } });
        }

        pub fn orderBy(self: Self, items: anytype) Query(E, R, W, @TypeOf(items), M, G, H, J, opts) {
            return self.rebuild(Query(E, R, W, @TypeOf(items), M, G, H, J, opts), .{ .o = items });
        }

        /// 结果行是 T：映射里写不同名、表达式、导航、聚合、toList 的字段，同名的列和嵌套对象可以不写
        pub fn select(self: Self, comptime T: type, mapping: anytype) Query(E, T, W, O, @TypeOf(mapping), G, H, J, opts) {
            // sortBy 已经按当时的候选把键换成了序号，换了结果类型候选就变了
            if (opts.sort != void) @compileError("call sortBy after select(...): its keys are the fields of the result");
            return self.rebuild(Query(E, T, W, O, @TypeOf(mapping), G, H, J, opts), .{ .m = mapping });
        }

        /// 分组：select 里的列要么在这里，要么在聚合里（编译期检查）
        pub fn groupBy(self: Self, keys: anytype) Query(E, R, W, O, M, @TypeOf(keys), H, J, opts) {
            return self.rebuild(Query(E, R, W, O, M, @TypeOf(keys), H, J, opts), .{ .g = keys });
        }

        pub fn having(self: Self, conds: anytype) Query(E, R, W, O, M, G, struct { H, @TypeOf(conds) }, J, opts) {
            return self.rebuild(Query(E, R, W, O, M, G, struct { H, @TypeOf(conds) }, J, opts), .{ .h = .{ self.h, conds } });
        }

        pub fn limit(self: Self, n: u32) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .limited = true })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .limited = true })), .{ .lim = n });
        }

        pub fn offset(self: Self, n: u32) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .limited = true })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .limited = true })), .{ .off = n });
        }

        /// 关掉实体声明的一个过滤条件：`.without(.soft_delete)` 软删除的行也查出来，`.without(.tenant)` 不按租户过滤。
        /// 根表、JOIN、子查询、toList 的第二条查询都不加
        pub fn without(self: Self, comptime f: orm.Filter) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.off(f) })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.off(f) })), .{});
        }

        /// 关掉所有过滤条件，租户除外（租户是受保护的，要关得单独 `.without(.tenant)`）；之后的 use 再打开
        pub fn withoutAll(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.offAll() })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.offAll() })), .{});
        }

        /// 打开一个过滤条件：执行器上关了的这条语句再打开，默认关着的（opt_in 的 data_scope）也加
        pub fn use(self: Self, comptime f: orm.Filter) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.use(f) })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.use(f) })), .{});
        }

        /// 按请求里的排序键排（`-amount,name` 或 `amount desc, name asc`），排在 orderBy 前面。
        /// keys：`.all` 是结果里所有标量字段（键就是字段名），或自己列出能排的键 `.{ .name = u.name, .hot = u.posts().count() }`。
        /// 候选在编译期规划好，运行期只挑；不认识的键是 error.InvalidRequest，原因（含能用的键）写进 diag
        pub fn sortBy(self: Self, request_sort: []const u8, keys: anytype, diag: *planner.Diag) dynamic.Error!Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .sort = @TypeOf(keys) })) {
            if (@TypeOf(keys) == @EnumLiteral() and keys != .all) @compileError("sortBy keys: .all or a struct of columns, e.g. .{ .name = u.name }");
            const Q = Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .sort = @TypeOf(keys) }));
            var out = self.rebuild(Q, .{});
            out.sort = try dynamic.packSort(request_sort, Q.plan.sort_keys, comptime dynamic.joinNames(Q.plan.sort_keys), diag);
            return out;
        }

        /// 每组前 n 条：按 partition 分组、组内按 order 排，每组只留前 n 条：`.perGroup(.{p.user_id}, .{p.score.desc()}, 3)`。
        /// 之后照常 where / select / orderBy（结果的顺序）/ limit / toPage；SQL 是 ROW_NUMBER() 加一层派生表。
        /// n 是参数而不是后面接 limit：查询自己的 limit / offset 还要用来分页
        pub fn perGroup(self: Self, partition: anytype, order: anytype, n: u32) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .group = PerGroup(@TypeOf(partition), @TypeOf(order)) })) {
            if (opts.group != void) @compileError("perGroup(...) is already set on this query");
            const Args = PerGroup(@TypeOf(partition), @TypeOf(order));
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .group = Args })), .{ .grp = Args{ .p = partition, .o = order, .n = n } });
        }

        /// 当派生表用（`FROM (这条查询) t0`）：`const top = q.select(TopPost, .{…}).asTable();`，之后的 where / orderBy / select /
        /// count / toPage 用派生实体的引用（refs.top_post）。结果类型要是实体模块里的派生实体（`pub const derived = "名字";`），
        /// 没写 select 时是实体本身。这条查询里的 orderBy + limit 先生效；外层根表上的条件能推进子查询时推进去
        /// （子查询有窗口 / 聚合 / 分页时不推）
        pub fn asTable(self: Self) Query(R, R, Empty, Empty, void, Empty, Empty, Empty, .{ .source = AsTable(Self) }) {
            comptime sourceRow("asTable()");
            return .{ .w = .{}, .o = .{}, .m = {}, .g = .{}, .h = .{}, .j = .{}, .src = .{ .q = self } };
        }

        /// UNION（去重）：两边选同一个结果类型（列按它的字段对齐），成员不带 orderBy / limit；
        /// 结果是以它为根表的查询，接着 where / orderBy / limit / count / toPage（用派生实体的引用）。union 是关键字，写 union_
        pub fn union_(self: Self, other: anytype) Query(R, R, Empty, Empty, void, Empty, Empty, Empty, .{ .source = UnionOf(Self, @TypeOf(other), false) }) {
            comptime sourceRow("union_");
            return .{ .w = .{}, .o = .{}, .m = {}, .g = .{}, .h = .{}, .j = .{}, .src = .{ .a = self, .b = other } };
        }

        /// UNION ALL（保留重复的行），其余同 union_
        pub fn unionAll(self: Self, other: anytype) Query(R, R, Empty, Empty, void, Empty, Empty, Empty, .{ .source = UnionOf(Self, @TypeOf(other), true) }) {
            comptime sourceRow("unionAll");
            return .{ .w = .{}, .o = .{}, .m = {}, .g = .{}, .h = .{}, .j = .{}, .src = .{ .a = self, .b = other } };
        }

        /// 结果类型能不能当子查询的行：派生实体（有列的引用），或者没写 select（实体本身）
        fn sourceRow(comptime what: []const u8) void {
            if (M != void and !orm.isDerived(R)) @compileError(what ++ ": the result type " ++ @typeName(R) ++ " is not a derived entity; declare it in the schema module with `pub const derived = \"name\";` and run zig build gen-refs, so its columns get references");
        }

        /// CTE：`WITH 名字 (列…) AS (q)`，名字和列来自 q 选的派生实体（`pub const derived = "big";`）。
        /// 之后用 `chain.from(Big)` 或 `.innerJoin(refs.big.as("b"), …)` 读它；后一个 CTE 能读前一个（先 with 前一个，
        /// 或写在后一个的查询上：会提到外面、排在前面）
        pub fn with(self: Self, q: anytype) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .ctes = struct { CtesSoFar, CteOf(@TypeOf(q), void) } })) {
            const C = struct { CtesSoFar, CteOf(@TypeOf(q), void) };
            const Q = Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .ctes = C }));
            return self.rebuild(Q, .{ .cte = C{ self.ctesSoFar(), .{ .q = q, .step = {} } } });
        }

        /// 递归的 CTE：`WITH RECURSIVE 名字 (列…) AS (q UNION ALL step)`。step 读这个 CTE 自己
        /// （`chain.from(Seq).where(.{s.n.lt(5)}).select(Seq, .{ .n = s.n.plus(1) })`），和 q 选同一个派生实体
        pub fn withRecursive(self: Self, q: anytype, step: anytype) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .ctes = struct { CtesSoFar, CteOf(@TypeOf(q), @TypeOf(step)) } })) {
            const C = struct { CtesSoFar, CteOf(@TypeOf(q), @TypeOf(step)) };
            const Q = Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .ctes = C }));
            return self.rebuild(Q, .{ .cte = C{ self.ctesSoFar(), .{ .q = q, .step = step } } });
        }

        const CtesSoFar = if (opts.ctes == void) Empty else opts.ctes;
        fn ctesSoFar(self: Self) CtesSoFar {
            return if (opts.ctes == void) .{} else self.cte;
        }

        /// SELECT … FOR UPDATE OF 根表：锁住查到的行直到事务结束。只能在事务里执行（toList / first / find），count / exists 不锁
        pub fn forUpdate(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .update })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .update })), .{});
        }
        /// 同 forUpdate，碰到被别的事务锁着的行立即报错（PG 的 55P03），不排队
        pub fn forUpdateNoWait(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .update_nowait })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .update_nowait })), .{});
        }
        /// 同 forUpdate，跳过被别的事务锁着的行（做任务队列：每个工作者拿到不同的行）
        pub fn forUpdateSkipLocked(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .update_skip_locked })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .update_skip_locked })), .{});
        }
        /// 共享锁：别人还能读、也能加共享锁，不能改
        pub fn forShare(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .share })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .share })), .{});
        }
        /// PG 的 FOR NO KEY UPDATE：不挡只引用这行主键的外键检查
        pub fn forNoKeyUpdate(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .no_key_update })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = .no_key_update })), .{});
        }

        /// SELECT DISTINCT：去掉重复的结果行
        pub fn distinct(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .distinct = true })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .distinct = true })), .{});
        }
        /// PG 的 DISTINCT ON：每组（这几个键相同的行）只留按 orderBy 排在最前的一行；键自动排在 ORDER BY 最前面
        pub fn distinctOn(self: Self, keys: anytype) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .distinct_on = @TypeOf(keys) })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .distinct_on = @TypeOf(keys) })), .{ .don = keys });
        }
        /// GROUP BY ROLLUP：除了每组，还有逐级的小计和总计（小计行里不分的键是 NULL，用 chain.grouping 区分）
        pub fn rollup(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .group_mode = .rollup })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .group_mode = .rollup })), .{});
        }
        /// GROUP BY CUBE：键的每种组合都汇总
        pub fn cube(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .group_mode = .cube })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .group_mode = .cube })), .{});
        }
        /// 优化器提示：`SELECT /*+ text */ …`（PG 要装 pg_hint_plan）
        pub fn hint(self: Self, comptime hint_text: []const u8) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .hint = hint_text })) {
            if (comptime std.mem.find(u8, hint_text, "*/") != null) @compileError("hint: the text must not contain */");
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .hint = hint_text })), .{});
        }

        /// 只渲染主查询（测试、日志用）。target 是方言（`.postgres`），或执行器（带上它的上下文和过滤开关）
        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !planner.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 执行：主查询一条，每个 toList 再一条（按父键批量取，不是每行一条）。结果和字符串都在 arena 里。
        /// 执行器上下文的类型上声明了 `pub const max_rows = n;` 时，没写 limit 的 toList 超过 n 行是 error.TooManyRows（只取 n + 1 行就知道）；
        /// limit、first、toPage 不受限
        pub fn toList(self: Self, db: anytype, arena: std.mem.Allocator) ![]R {
            if (opts.lock != .none and comptime isReadOnly(@TypeOf(db))) @compileError("forUpdate() / forShare() lock rows, which a read-only executor (orm.readOnly) does not allow");
            if (opts.lock != .none and !comptime isTransaction(@TypeOf(db))) @compileError("forUpdate() locks rows until the transaction ends; run it on a transaction (db.begin())");
            const C = CtxOf(@TypeOf(db));
            if (comptime @hasDecl(C, "max_rows") and !opts.limited) {
                if (self.lim == null) {
                    var capped = self;
                    capped.lim = C.max_rows + 1;
                    const rows = (try load(R, plan, opts.filters, capped, capped, db, arena)).items;
                    if (rows.len > C.max_rows) return error.TooManyRows;
                    return rows;
                }
            }
            return (try load(R, plan, opts.filters, self, self, db, arena)).items;
        }

        /// 流式读：服务器端游标（DECLARE … CURSOR / FETCH n），一次取 batch_size 行，不把整个结果读进内存。
        /// `var it = try q.stream(&db, gpa, .{}); defer it.deinit(); while (try it.next()) |row| …`，每行在下一次 next() 之前有效。
        /// 不在事务里时自己开一个（游标要在事务里），deinit 时结束；中途不读了直接 deinit，连接照常还回去。
        /// gpa 放这一批的行（每批清空）。带 toList(...) / first(...) 导航的查询不能流式读（它们要先拿到全部父键）
        pub fn stream(self: Self, db: anytype, gpa: std.mem.Allocator, sopts: StreamOpts) !Stream(R, plan.template(envOf(@TypeOf(db))).columns, @TypeOf(db)) {
            if (comptime plan.includes.len > 0) @compileError("stream() reads one batch at a time; toList(...) / first(...) navigations need the whole result first (use toList)");
            if (opts.lock != .none) @compileError("stream() cannot lock rows; use toList on a transaction");
            if (sopts.batch_size == 0) return error.InvalidBatchSize;
            return Stream(R, plan.template(envOf(@TypeOf(db))).columns, @TypeOf(db)).open(db, gpa, sopts.batch_size, plan, self);
        }

        /// 第一行（LIMIT 1），没有就是 null
        pub fn first(self: Self, db: anytype, arena: std.mem.Allocator) !?R {
            const rows = try self.limit(1).toList(db, arena);
            return if (rows.len == 0) null else rows[0];
        }

        /// 按主键取一行（之前的 where、select 照样生效），没有就是 null。
        /// 主键一列时 key 是那一列的值；复合主键是带这几个字段的结构体 `.{ .user_id = 1, .role_id = 2 }`
        pub fn find(self: Self, db: anytype, arena: std.mem.Allocator, key: anytype) !?R {
            return self.where(.{ByKey(E, Norm(@TypeOf(key))){ .key = key }}).first(db, arena);
        }

        /// 符合条件的行数（不管 select、orderBy、limit）
        pub fn count(self: Self, db: anytype, arena: std.mem.Allocator) !i64 {
            const rows = try runRows(count_plan, self, db, arena);
            return orm.fromValue(i64, arena, rows[0][0]);
        }

        // ── 整个查询的聚合：条件照常生效，排序不写；带了 limit / offset 是 error.AggregateWithLimit（聚合的是全部行，不是一页）──
        pub fn sum(self: Self, db: anytype, arena: std.mem.Allocator, c: anytype) !AggType(.sum, @TypeOf(c).ColType) {
            return self.aggregate(.sum, db, arena, c);
        }
        pub fn avg(self: Self, db: anytype, arena: std.mem.Allocator, c: anytype) !AggType(.avg, @TypeOf(c).ColType) {
            return self.aggregate(.avg, db, arena, c);
        }
        pub fn max(self: Self, db: anytype, arena: std.mem.Allocator, c: anytype) !AggType(.max, @TypeOf(c).ColType) {
            return self.aggregate(.max, db, arena, c);
        }
        pub fn min(self: Self, db: anytype, arena: std.mem.Allocator, c: anytype) !AggType(.min, @TypeOf(c).ColType) {
            return self.aggregate(.min, db, arena, c);
        }
        /// 不同的值有几个
        pub fn countDistinct(self: Self, db: anytype, arena: std.mem.Allocator, c: anytype) !i64 {
            return self.aggregate(.count_distinct, db, arena, c);
        }

        fn aggregate(self: Self, comptime op: orm.AggOp, db: anytype, arena: std.mem.Allocator, c: anytype) !AggType(op, @TypeOf(c).ColType) {
            if (self.lim != null or self.off != null) return error.AggregateWithLimit;
            const P = comptime aggPlan(op, @TypeOf(c));
            const rows = try runRows(P, withField(self, "__agg", c), db, arena);
            return orm.fromValue(AggType(op, @TypeOf(c).ColType), arena, rows[0][0]);
        }

        fn aggPlan(comptime op: orm.AggOp, comptime C: type) Plan {
            if (!isOperand(C)) @compileError("aggregate: pass a column or expression, e.g. p.amount");
            if (G != Empty or opts.group != void) @compileError("aggregate over a grouped / perGroup query: select the aggregates in select(...) instead");
            var lw: orm.Lower = .{};
            var spec: orm.SelectSpec = .{ .table = orm.tableOf(E), .filters = opts.filters };
            lowerCommon(&.{}, &lw, &spec);
            spec.columns = &.{.{ .e = .{ .agg = .{ .op = op, .arg = orm.box(orm.Expr, C.operand(&.{"__agg"}, &lw)) } }, .as = "v" }};
            return .{ .spec = spec, .srcs = lw.srcs };
        }

        /// 多态实体（实体上声明了 variants）：每行按判别列收窄成联合
        pub fn toVariants(self: Self, db: anytype, arena: std.mem.Allocator) ![]orm.VariantRow(E) {
            if (R != E) @compileError("toVariants reads whole rows of " ++ @typeName(E) ++ "; drop select(...)");
            const rows = try self.toList(db, arena);
            const out = try arena.alloc(orm.VariantRow(E), rows.len);
            for (out, rows) |*o, r| o.* = try orm.toVariant(E, r);
            return out;
        }

        /// 多态实体里只要一种子类型：加「判别列 = 它」，结果是这种子类型的行
        pub fn variant(self: Self, comptime tag: orm.VariantTag(E)) VariantQuery(E, @TypeOf(self.where(.{variantCond(E, tag)})), tag) {
            if (R != E) @compileError("variant(...) reads whole rows of " ++ @typeName(E) ++ "; drop select(...)");
            return .{ .q = self.where(.{variantCond(E, tag)}) };
        }

        /// 恰好一行：没有是 error.NotFound，多于一行是 error.TooManyRows（取 2 行来判断）
        pub fn single(self: Self, db: anytype, arena: std.mem.Allocator) !R {
            const rows = try self.limit(2).toList(db, arena);
            return switch (rows.len) {
                0 => error.NotFound,
                1 => rows[0],
                else => error.TooManyRows,
            };
        }

        /// 第一行，没有是 error.NotFound（按主键找不到就报错写 `find(…) orelse return error.NotFound`）
        pub fn firstOrThrow(self: Self, db: anytype, arena: std.mem.Allocator) !R {
            return (try self.first(db, arena)) orelse error.NotFound;
        }

        /// 按主键的条件（和 find 一样的键），之后照常接别的
        pub fn whereKey(self: Self, key: anytype) Query(E, R, struct { W, struct { ByKey(E, Norm(@TypeOf(key))) } }, O, M, G, H, J, opts) {
            return self.where(@as(struct { ByKey(E, Norm(@TypeOf(key))) }, .{.{ .key = key }}));
        }

        /// 主键在这一组里（切片）：一列主键是 `= ANY($n)`，复合主键每列一个数组参数 `(a, b) IN (SELECT * FROM UNNEST(…))`；
        /// 空切片一行都不匹配
        pub fn whereKeys(self: Self, keys: anytype) Query(E, R, struct { W, struct { ByKeys(E, @TypeOf(keys)) } }, O, M, G, H, J, opts) {
            return self.where(@as(struct { ByKeys(E, @TypeOf(keys)) }, .{.{ .keys = keys }}));
        }

        /// PG 的执行计划：`EXPLAIN (FORMAT JSON) 主查询`，返回 JSON 文字（在 arena 里）
        pub fn explain(self: Self, db: anytype, arena: std.mem.Allocator) ![]const u8 {
            if (comptime dialectOf(@TypeOf(db)) != .postgres) @compileError("explain() is only supported on PostgreSQL");
            const st = try renderTo(plan, db, self, arena);
            const rows = try db.query(arena, try std.mem.concat(arena, u8, &.{ "EXPLAIN (FORMAT JSON) ", st.sql }), st.params);
            if (rows.len == 0 or rows[0][0] != .text) return error.UnexpectedResult;
            return rows[0][0].text;
        }

        /// 按 id / 父 id 把结果行拼成树：`.toTree(db, arena, .{ .id = .id, .parent = .parent_id })`，
        /// 结果类型里要有 `children: []const @This() = &.{}`（名字可以换：`.children = .items`）。
        /// 父节点不在结果里的行是根；兄弟的顺序就是查询的顺序；行里有环是 error.TreeCycle
        pub fn toTree(self: Self, db: anytype, arena: std.mem.Allocator, comptime keys: anytype) ![]R {
            return buildTree(R, keys, try self.toList(db, arena), arena);
        }

        /// 有没有符合条件的行（SELECT 1 … LIMIT 1）
        pub fn exists(self: Self, db: anytype, arena: std.mem.Allocator) !bool {
            return (try runRows(exists_plan, self, db, arena)).len > 0;
        }

        /// 列表页的表格请求（`chain.parseTableRequest` 解析的）：表头筛选（filter.键，值在其中）、关键字（search.键，包含）、
        /// 条件树（condition）、排序（sort，排在 orderBy 前面）、分页；返回一页和总数（请求带了 total 时不再 COUNT）。
        /// allow：`.{ .filterable = .all, .sortable = .all }`，或自己列 `.{ .name = u.name }`；没写的一项是都不允许。
        /// 键是结果里的字段名（前端看到的 JSON 字段），请求里的文字按字段的类型解析。`.strict = false` 时忽略不认识的键。
        /// 条件的形状在运行期才知道，走运行期规划器。请求不对是 error.InvalidRequest，原因写进 diag
        pub fn table(self: Self, db: anytype, arena: std.mem.Allocator, request: TableRequest, allow: anytype, diag: *Diag) !Page(R) {
            const A = @TypeOf(allow);
            const filterable = comptime tableColumns(E, R, plan.spec.columns, if (@hasField(A, "filterable")) @TypeOf(allow.filterable) else void);
            const sortable = comptime tableColumns(E, R, plan.spec.columns, if (@hasField(A, "sortable")) @TypeOf(allow.sortable) else void);
            const strict = if (@hasField(A, "strict")) allow.strict else true;
            const env = comptime envOf(@TypeOf(db));
            const ctx = ctxOf(db);
            // 不带请求部分的模板要的上下文字段在编译期检查（和 toList 一样，执行器漏了租户是编译错误）
            _ = try ctxValues(arena, comptime plan.template(env).ctx, void, ctx);

            var q = self;
            q.lim = request.page_size;
            q.off = (request.page - 1) * request.page_size;
            const base = try values(arena, plan.srcs, q);
            var x: dynamic.Extra = .{ .arena = arena, .diag = diag, .base = plan.srcs.len };
            try dynamic.build(filterable, sortable, request, strict, &x);

            var spec = plan.spec;
            spec.filters = comptime plan.spec.filters.both(env.filters);
            spec.params = @intCast(plan.srcs.len + x.vals.items.len);
            spec.where = try concat(arena, orm.Expr, spec.where, x.where.items);
            spec.order_by = try concat(arena, orm.Order, x.order.items, spec.order_by);
            const t = try planner.planSelect(arena, spec, env.d, diag);
            const st = try planner.render(arena, t, try runtimeValues(arena, &base, x.vals.items, t.ctx, ctx, diag));
            const rows = try db.query(arena, st.sql, st.params);
            const items = (try assemble(R, plan, opts.filters, self, rows, db, arena)).items;

            // 总数：同样的条件（count 的参数序号和主查询的前几个一致：都是先降 join 再降 where）
            const total = request.total orelse blk: {
                var cs = count_plan.spec;
                cs.filters = comptime count_plan.spec.filters.both(env.filters);
                cs.params = spec.params;
                cs.where = try concat(arena, orm.Expr, cs.where, x.where.items);
                const ct = try planner.planSelect(arena, cs, env.d, diag);
                const cst = try planner.render(arena, ct, try runtimeValues(arena, &base, x.vals.items, ct.ctx, ctx, diag));
                break :blk try orm.fromValue(i64, arena, (try db.query(arena, cst.sql, cst.params))[0][0]);
            };
            return .{ .rows = items, .total = total, .page = request.page, .size = request.page_size };
        }

        /// 倒过来排序的主查询（深分页用）
        const reversed_plan = blk: {
            var rp = plan;
            var ob: [plan.spec.order_by.len]orm.Order = undefined;
            for (plan.spec.order_by, &ob) |o, *r| r.* = .{ .e = o.e, .desc = !o.desc };
            const final = ob;
            rp.spec.order_by = &final;
            break :blk rp;
        };

        /// 第 page 页（从 1 起），每页 size 行，同时给出总行数。
        /// 执行器上下文的类型上声明了 `pub const reverse_page_after = n;` 时，偏移量过了 n 且过了总数的一半，
        /// 倒过来排序从末尾取再翻回来（深分页少跳过很多行；要有 orderBy）
        pub fn toPage(self: Self, db: anytype, arena: std.mem.Allocator, page: u32, size: u32) !Page(R) {
            const total = try self.count(db, arena);
            const C = CtxOf(@TypeOf(db));
            if (comptime @hasDecl(C, "reverse_page_after") and plan.spec.order_by.len > 0 and plan.includes.len == 0) {
                const skip: i64 = @as(i64, @max(page, 1) - 1) * size;
                if (skip > C.reverse_page_after and skip * 2 > total) {
                    if (skip >= total) return .{ .rows = &.{}, .total = total, .page = @max(page, 1), .size = size };
                    const end = @min(total, skip + size);
                    var q = self;
                    q.lim = @intCast(end - skip);
                    q.off = @intCast(total - end);
                    const rows = (try load(R, reversed_plan, opts.filters, q, q, db, arena)).items;
                    std.mem.reverse(R, rows);
                    return .{ .rows = rows, .total = total, .page = @max(page, 1), .size = size };
                }
            }
            const rows = try self.limit(size).offset((@max(page, 1) - 1) * size).toList(db, arena);
            return .{ .rows = rows, .total = total, .page = @max(page, 1), .size = size };
        }
    };
}

/// 按执行器渲染并执行，取回结果行（字符串在 arena 里）
fn runRows(comptime plan: anytype, args: anytype, db: anytype, arena: std.mem.Allocator) ![]const []const orm.Value {
    const st = try renderTo(plan, db, args, arena);
    return db.query(arena, st.sql, st.params);
}

/// 按执行器渲染并执行，取回影响的行数；带版本条件的写入改到 0 行是 error.VersionConflict。
/// key：按主键的写入给审计事件的主键值
fn runExec(comptime plan: WritePlan, args: anytype, db: anytype, arena: std.mem.Allocator, key: []const orm.Value) !u64 {
    comptime noWrites(@TypeOf(db));
    const before = try beforeRows(plan, args, db, arena);
    const st = try renderTo(plan, db, args, arena);
    const n = try db.exec(arena, st.sql, st.params);
    if (plan.versioned and n == 0) return error.VersionConflict;
    try afterWrite(plan, db, arena, st, n, key, comptime setNames(plan.spec), before);
    return n;
}

/// 带 RETURNING 的写入：取回返回的行，审计事件的主键是每行的第一列（id）
fn runWriteRows(comptime plan: WritePlan, args: anytype, db: anytype, arena: std.mem.Allocator) ![]const []const orm.Value {
    comptime noWrites(@TypeOf(db));
    const before = try beforeRows(plan, args, db, arena);
    const st = try renderTo(plan, db, args, arena);
    const rows = try db.query(arena, st.sql, st.params);
    if (@hasDecl(CtxOf(@TypeOf(db)), "onWrite")) {
        const key = try arena.alloc(orm.Value, if (plan.spec.returning.len > 0) rows.len else 0);
        for (key, rows) |*k, row| k.* = row[0];
        try afterWrite(plan, db, arena, st, rows.len, key, comptime setNames(plan.spec), before);
    }
    return rows;
}

/// 审计事件里「写了哪些列」：set 的列加上规则填的（insert 的租户 / 版本 / on_insert，update 的 on_update）
fn setNames(comptime spec: orm.WriteSpec) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (spec.set) |s| out = out ++ &[_][]const u8{s.field};
    const t = spec.table;
    const fills: []const orm.Auto = switch (spec.kind) {
        .insert => t.on_insert,
        .update => t.on_update,
        .delete => &.{},
    };
    for (fills) |a| {
        const given = for (spec.set) |s| {
            if (std.mem.eql(u8, s.field, a.field)) break true;
        } else false;
        if (!given) out = out ++ &[_][]const u8{a.field};
    }
    return out;
}

/// 执行器上下文的类型上声明了 `pub const audit_before = true;` 时：改 / 删之前按同样的条件（和过滤条件）读出要写的整行，
/// 放进审计事件（列按实体字段的顺序，`ev.beforeRows(E)` 解码成实体）。批量更新（UNNEST）不读
fn beforeRows(comptime plan: WritePlan, args: anytype, db: anytype, arena: std.mem.Allocator) ![]const []const orm.Value {
    const C = CtxOf(@TypeOf(db));
    if (comptime !(@hasDecl(C, "audit_before") and C.audit_before and @hasDecl(C, "onWrite")) or plan.spec.kind == .insert or plan.spec.unnest) return &.{};
    const select: Plan = comptime .{ .spec = .{
        .table = plan.spec.table,
        .where = plan.spec.where,
        .order_by = plan.spec.order_by,
        .limit = plan.spec.limit,
        .filters = plan.spec.filters,
        .scope_kind = if (plan.spec.kind == .update) .update else .delete,
    }, .srcs = plan.srcs };
    return runRows(select, args, db, arena);
}

/// 写入后的审计事件（用户 2026-12-03 定）：执行器上下文的类型上声明
/// `pub fn onWrite(ctx: Ctx, db: anytype, ev: chain.WriteEvent) !void`，每次写入成功后调用。
/// db 是同一个执行器（在事务里就是同一个事务）去掉上下文以后的那个：用它写审计表不会再触发钩子（也没有租户等上下文）。
/// 钩子返回错误时这次写入就失败（在事务里会回滚）。
pub const WriteEvent = struct {
    kind: Kind,
    /// 表名和实体的类型名
    table: []const u8,
    entity: []const u8,
    sql: []const u8,
    params: []const orm.Value,
    /// 影响的行数
    affected: u64,
    /// 按主键的写入（`entity(row)`）是主键的值；返回 id 的插入是新行的 id；其余是空的
    key: []const orm.Value = &.{},
    /// 写了哪些列（字段名）：insert / update 是给的列加上规则填的（on_insert / on_update），delete 是空的
    set: []const []const u8 = &.{},
    /// 改 / 删之前的整行（执行器上下文的类型上 `pub const audit_before = true;` 时才读），列按实体字段的顺序
    before: []const []const orm.Value = &.{},
    /// 这次写入用的 arena（事件里的字符串在它里面，钩子里的写入也用它）
    arena: std.mem.Allocator,

    pub const Kind = enum { insert, update, delete, soft_delete };

    /// before 解码成实体（列类型自己的 fromSql：加密列是明文、时刻、小数…）
    pub fn beforeRows(ev: WriteEvent, comptime E: type) ![]E {
        const names = comptime orm.columnFields(E);
        const out = try ev.arena.alloc(E, ev.before.len);
        for (out, ev.before) |*x, row| x.* = try decode(E, names, "", &.{}, row, ev.arena);
        return out;
    }
};

fn afterWrite(comptime plan: WritePlan, db: anytype, arena: std.mem.Allocator, st: planner.Statement, affected: u64, key: []const orm.Value, set: []const []const u8, before: []const []const orm.Value) !void {
    const C = CtxOf(@TypeOf(db));
    if (comptime !@hasDecl(C, "onWrite")) return;
    const soft = comptime plan.spec.table.soft_delete != null and plan.spec.filters.both(envOf(@TypeOf(db)).filters).soft_delete;
    try C.onWrite(ctxOf(db), innerOf(db), .{
        .kind = switch (plan.spec.kind) {
            .insert => .insert,
            .update => .update,
            .delete => if (soft) .soft_delete else .delete,
        },
        .table = plan.spec.table.name,
        .entity = plan.spec.table.entity,
        .sql = st.sql,
        .params = st.params,
        .affected = affected,
        // 主键值可能在调用方的栈上：复制进 arena，和事件里的其它东西一样活到 arena 释放
        .key = try arena.dupe(orm.Value, key),
        .set = set,
        .before = before,
        .arena = arena,
    });
}

/// 带上下文的执行器里面的那个（没有上下文和钩子）
fn InnerOf(comptime Db: type) type {
    const I = @FieldType(Base(Db), "inner");
    return if (@typeInfo(I) == .pointer) I else *I;
}

fn innerOf(db: anytype) InnerOf(@TypeOf(db)) {
    return if (comptime @typeInfo(@FieldType(Base(@TypeOf(db)), "inner")) == .pointer) db.inner else &db.inner;
}

fn Loaded(comptime Row: type) type {
    return struct { items: []Row, rows: []const []const orm.Value };
}

fn load(comptime Row: type, comptime plan: Plan, comptime filters: orm.Filters, root: anytype, args: anytype, db: anytype, arena: std.mem.Allocator) !Loaded(Row) {
    return assemble(Row, plan, filters, root, try runRows(plan, args, db, arena), db, arena);
}

/// 结果行 → 结果类型，再按父键跑每个 toList 的第二条查询（主查询是编译期还是运行期规划的都一样：结果列相同）
fn assemble(comptime Row: type, comptime plan: Plan, comptime filters: orm.Filters, root: anytype, rows: []const []const orm.Value, db: anytype, arena: std.mem.Allocator) !Loaded(Row) {
    const columns = comptime plan.template(envOf(@TypeOf(db))).columns;
    const items = try arena.alloc(Row, rows.len);
    for (rows, items) |row, *item| item.* = try decode(Row, columns, "", plan.includes, row, arena);
    inline for (plan.includes) |inc| {
        const n = inc.keys.len;
        const child = comptime childPlan(inc, filters);
        const child_cols = comptime child.template(envOf(@TypeOf(db))).columns;
        const key_at = comptime blk: {
            var out: [n]usize = undefined;
            for (inc.keys, &out) |k, *o| o.* = indexOf(columns, k);
            break :blk out;
        };
        const parent_at = comptime blk: {
            var out: [n]usize = undefined;
            for (&out, 0..) |*o, i| o.* = indexOf(child_cols, parentName(i));
            break :blk out;
        };
        // 一批父键只查一次；空的（NULL、空串、全空白）不去查
        const Key = KeyTuple(n);
        var keys: std.ArrayList(Key) = .empty;
        for (rows) |row| {
            var k: Key = undefined;
            var usable = true;
            inline for (0..n) |i| {
                k[i] = row[key_at[i]];
                usable = usable and !blankKey(k[i]);
            }
            if (!usable) continue;
            for (keys.items) |x| {
                if (sameKey(n, x, k)) break;
            } else try keys.append(arena, k);
        }
        const loaded = if (keys.items.len == 0) Loaded(inc.Child){ .items = &.{}, .rows = &.{} } else blk: {
            const list = if (n == 1) list: {
                const one = try arena.alloc(orm.Value, keys.items.len);
                for (keys.items, one) |k, *o| o.* = k[0];
                break :list @as([]const orm.Value, one);
            } else @as([]const Key, keys.items);
            break :blk try load(inc.Child, child, filters, root, withField(root, "__keys", list), db, arena);
        };
        for (rows, items) |row, *item| {
            var k: Key = undefined;
            inline for (0..n) |i| k[i] = row[key_at[i]];
            if (inc.one) {
                // first / fillOne：第二条查询里每个父项的第一条
                @field(item, inc.field) = for (loaded.rows, loaded.items) |cr, c| {
                    if (parentIs(n, cr, parent_at, k)) break c;
                } else null;
            } else {
                var list: std.ArrayList(inc.Child) = .empty;
                for (loaded.rows, loaded.items) |cr, c| if (parentIs(n, cr, parent_at, k)) try list.append(arena, c);
                @field(item, inc.field) = list.items;
            }
        }
    }
    return .{ .items = items, .rows = rows };
}

/// n 列的父键：元组（复合键的第二条查询按字段 "0"、"1" 取每列的数组参数）
fn KeyTuple(comptime n: usize) type {
    const types: [n]type = @splat(orm.Value);
    return @Tuple(&types);
}

fn blankKey(v: orm.Value) bool {
    return switch (v) {
        .null => true,
        .text => |s| std.mem.trim(u8, s, " \t\r\n").len == 0,
        else => false,
    };
}

fn sameKey(comptime n: usize, a: KeyTuple(n), b: KeyTuple(n)) bool {
    inline for (0..n) |i| if (!valueEql(a[i], b[i])) return false;
    return true;
}

fn parentIs(comptime n: usize, row: []const orm.Value, comptime at: [n]usize, k: KeyTuple(n)) bool {
    inline for (0..n) |i| if (!valueEql(row[at[i]], k[i])) return false;
    return true;
}

/// 两个值相等（文字比内容：两条查询取回来的串不在同一块内存）
fn valueEql(a: orm.Value, b: orm.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .text => |s| std.mem.eql(u8, s, b.text),
        .list => false,
        else => std.meta.eql(a, b),
    };
}

fn indexOf(comptime names: []const []const u8, comptime name: []const u8) usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    @compileError("no result column '" ++ name ++ "'");
}

/// 一行 → 结果类型：一对多字段先空着（由 include 填），嵌套对象按 `prefix字段__` 的列拼，可空对象看 `__n_` 列是不是 NULL。
/// 结构体字段有同名的列时是一列（JSON 列、时刻、小数这类自己解码的类型），没有才是嵌套对象。
fn decode(comptime T: type, comptime columns: []const []const u8, comptime prefix: []const u8, comptime incs: []const IncludeInfo, row: []const orm.Value, arena: std.mem.Allocator) !T {
    var out: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attrs| {
        const Obj = if (@typeInfo(FT) == .optional) @typeInfo(FT).optional.child else FT;
        if (comptime !isIncluded(incs, name) and !hasColumn(columns, prefix ++ name) and attrs.defaultValue(FT) != null and
            (@typeInfo(Obj) != .@"struct" or !hasColumn(columns, "__n_" ++ prefix ++ name) and !hasPrefix(columns, prefix ++ name ++ "__")))
        {
            @field(out, name) = comptime attrs.defaultValue(FT).?;
        } else if (comptime isIncluded(incs, name)) {
            @field(out, name) = if (comptime @typeInfo(FT) == .optional) null else &.{};
        } else if (comptime @typeInfo(Obj) == .@"struct" and !hasColumn(columns, prefix ++ name)) {
            const child_prefix = prefix ++ name ++ "__";
            if (@typeInfo(FT) == .optional) {
                const null_at = comptime indexOf(columns, "__n_" ++ prefix ++ name);
                @field(out, name) = if (row[null_at] == .null) null else try decode(Obj, columns, child_prefix, &.{}, row, arena);
            } else {
                @field(out, name) = try decode(Obj, columns, child_prefix, &.{}, row, arena);
            }
        } else {
            @field(out, name) = try orm.fromValue(FT, arena, row[comptime indexOf(columns, prefix ++ name)]);
        }
    }
    return out;
}

fn hasDefault(comptime T: type, comptime name: []const u8) bool {
    const info = @typeInfo(T).@"struct";
    for (info.field_names, info.field_types, info.field_attrs) |f, FT, a| if (std.mem.eql(u8, f, name)) return a.defaultValue(FT) != null;
    return false;
}

fn hasPrefix(comptime names: []const []const u8, comptime prefix: []const u8) bool {
    for (names) |n| if (std.mem.startsWith(u8, n, prefix)) return true;
    return false;
}

fn hasColumn(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn isIncluded(comptime incs: []const IncludeInfo, comptime name: []const u8) bool {
    for (incs) |inc| if (std.mem.eql(u8, inc.field, name)) return true;
    return false;
}

// ───────── 写入 ─────────

/// 实体的主键（find、按主键的写入要用）
fn keyOf(comptime E: type) []const []const u8 {
    const pk = orm.primaryKey(E);
    if (pk.len == 0) @compileError(@typeName(E) ++ " has no primary key; declare `pub const primary_key = .field` (or a tuple of fields)");
    return pk;
}

/// 按主键的条件：主键一列时 key 是那一列的值，复合主键时是带这几个字段的结构体
fn ByKey(comptime E: type, comptime K: type) type {
    return struct {
        key: K,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const pk = keyOf(E);
            if (pk.len > 1) {
                if (@typeInfo(K) != .@"struct") @compileError(@typeName(E) ++ " has a composite primary key; pass a struct with its fields, e.g. .{ ." ++ pk[0] ++ " = …, ." ++ pk[1] ++ " = … }");
                for (@typeInfo(K).@"struct".field_names) |f| if (!orm.isKey(E, f)) @compileError("key field '" ++ f ++ "' is not part of the primary key of " ++ @typeName(E));
            }
            var items: []const orm.Expr = &.{};
            for (pk) |f| {
                if (pk.len > 1 and !@hasField(K, f)) @compileError("the key of " ++ @typeName(E) ++ " needs field '" ++ f ++ "'");
                const V = if (pk.len == 1) K else @FieldType(K, f);
                orm.checkOperand(@FieldType(E, f), V, @typeName(E) ++ "." ++ f);
                const path = if (pk.len == 1) deeper(src, &.{"key"}) else deeper(src, &.{ "key", f });
                items = items ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", f), lw.param(path))};
            }
            return orm.allOf(items);
        }
    };
}

/// 主键在一组里（whereKeys）：keys 是主键值的切片，复合主键是带这几个字段的结构体的切片。
/// 一列主键是一个数组参数；复合主键每列一个数组参数，按行对齐比较
fn ByKeys(comptime E: type, comptime Ks: type) type {
    return struct {
        keys: Ks,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const pk = keyOf(E);
            const K = ElemOf(Ks) orelse @compileError("whereKeys takes a slice of keys");
            const path = deeper(src, &.{"keys"});
            if (pk.len == 1) {
                orm.checkOperand(@FieldType(E, pk[0]), K, @typeName(E) ++ "." ++ pk[0]);
                return orm.cmp(.eq_any, orm.col("", "", pk[0]), lw.list(path));
            }
            if (@typeInfo(K) != .@"struct") @compileError(@typeName(E) ++ " has a composite primary key; pass a slice of structs with its fields");
            // (a, b) IN (SELECT * FROM UNNEST(CAST($1 AS integer[]), CAST($2 AS integer[])))：数组参数写明类型，PG 才推得出 UNNEST 的列
            var parts: []const []const u8 = &.{"("};
            var args: []const orm.Expr = &.{};
            for (pk, 0..) |f, i| {
                if (!@hasField(K, f)) @compileError("the keys of " ++ @typeName(E) ++ " need field '" ++ f ++ "'");
                orm.checkOperand(@FieldType(E, f), @FieldType(K, f), @typeName(E) ++ "." ++ f);
                if (i > 0) parts = parts ++ &[_][]const u8{", "};
                args = args ++ &[_]orm.Expr{orm.col("", "", f)};
            }
            for (pk, 0..) |f, i| {
                parts = parts ++ &[_][]const u8{(if (i == 0) ") IN (SELECT * FROM UNNEST(CAST(" else " AS " ++ pgArray(E, pk[i - 1]) ++ "), CAST(")};
                args = args ++ &[_]orm.Expr{lw.listOf(path, f)};
            }
            return .{ .sql = .{ .parts = parts ++ &[_][]const u8{" AS " ++ pgArray(E, pk[pk.len - 1]) ++ ")))"}, .args = args } };
        }
    };
}

fn pgArray(comptime E: type, comptime f: []const u8) []const u8 {
    return orm.types.columnType(orm.Unwrap(@FieldType(E, f)), "postgres") ++ "[]";
}

/// toTree：行按 id / 父 id 拼成树。节点是值，子节点要先拼好（自底向上）；从根走不到的行在环上
fn buildTree(comptime R: type, comptime keys: anytype, rows: []R, arena: std.mem.Allocator) ![]R {
    const id_f = @tagName(keys.id);
    const parent_f = @tagName(keys.parent);
    const kids_f = if (@hasField(@TypeOf(keys), "children")) @tagName(keys.children) else "children";
    if (!@hasField(R, kids_f)) @compileError("toTree: " ++ @typeName(R) ++ " needs a field `" ++ kids_f ++ ": []const @This() = &.{}`");
    const kids = try arena.alloc(std.ArrayList(usize), rows.len);
    for (kids) |*k| k.* = .empty;
    var roots: std.ArrayList(usize) = .empty;
    for (rows, 0..) |row, i| {
        const parent = @field(row, parent_f);
        const at: ?usize = if (optionalOf(parent)) |pv| for (rows, 0..) |other, j| {
            if (std.meta.eql(@field(other, id_f), pv)) break j;
        } else null else null;
        if (at) |j| try kids[j].append(arena, i) else try roots.append(arena, i);
    }
    const done = try arena.alloc(bool, rows.len);
    @memset(done, false);
    const out = try arena.alloc(R, roots.items.len);
    for (out, roots.items) |*o, i| o.* = try treeNode(R, kids_f, rows, kids, done, i, arena);
    for (done) |d| if (!d) return error.TreeCycle;
    return out;
}

fn treeNode(comptime R: type, comptime kids_f: []const u8, rows: []R, kids: []std.ArrayList(usize), done: []bool, i: usize, arena: std.mem.Allocator) !R {
    done[i] = true;
    var node = rows[i];
    const children = try arena.alloc(R, kids[i].items.len);
    for (children, kids[i].items) |*c, k| c.* = try treeNode(R, kids_f, rows, kids, done, k, arena);
    @field(node, kids_f) = children;
    return node;
}

/// 可空值拆开；不可空的原样
fn optionalOf(v: anytype) ?orm.Unwrap(@TypeOf(v)) {
    return v;
}

/// 写哪些列（values / entity / entities 的 columns(…)）：全部、只写值不是 null 的、只写值是 null 的。
/// 不是 all 时写哪几列要看值，语句在运行期规划（同一个规划器）
pub const Columns = enum { all, not_null, null };

/// 按主键写一行：`update(E).entity(row)` 改主键以外的列，`delete(E).entity(row)` 删这一行。
/// 更新不改库生成的列、租户列、on_insert 的列、只插入的列、软删除列；on_update 的列和版本列由规则写。
/// 有乐观锁时条件带上 `版本 = row 里的版本`，改 / 删到 0 行是 error.VersionConflict（ignoreVersion 时不带、也不换版本）。
pub fn EntityWrite(comptime E: type, comptime kind: enum { update, delete }, comptime o: WriteOpts, comptime cols: Columns) type {
    return struct {
        row: E,
        const Self = @This();
        const versioned = orm.tableOf(E).version != null and o.version != .ignore;

        const plan: WritePlan = blk: {
            var lw: orm.Lower = .{};
            var set: []const orm.WriteSpec.Assign = &.{};
            if (kind == .update) {
                for (updatable(E)) |f| set = set ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = lw.param(&.{ "row", f }) }};
                if (set.len == 0) @compileError("update(" ++ @typeName(E) ++ ").entity: no column to update (all are primary key, generated or filled by rules)");
            }
            var where: []const orm.Expr = &.{};
            for (keyOf(E)) |f| where = where ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", f), lw.param(&.{ "row", f }))};
            if (versioned) {
                const v = orm.tableOf(E).version.?;
                where = where ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", v.name), lw.param(&.{ "row", v.name }))};
            }
            break :blk .{
                .spec = .{ .kind = if (kind == .update) .update else .delete, .table = orm.tableOf(E), .set = set, .where = where, .filters = o.filters, .bump_version = o.version != .ignore },
                .srcs = lw.srcs,
                .entity = E,
                .versioned = versioned,
            };
        };

        /// 只写值不是 null 的列（`.not_null`）或只写是 null 的（`.null`）
        pub fn columns(self: Self, comptime c: Columns) EntityWrite(E, kind, o, c) {
            return .{ .row = self.row };
        }

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !planner.Statement {
            if (cols == .all) return renderTo(plan, target, self, arena);
            const mask = try nullMask(E, arena, plan.spec.set, self.row, cols);
            return renderPicked(plan, mask, self, target, arena);
        }

        /// 返回改到 / 删掉的行数（0 是这个主键的行已经不在了；有乐观锁时是 error.VersionConflict）
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            const pk = comptime keyOf(E);
            var key: [pk.len]orm.Value = undefined;
            inline for (pk, 0..) |f, i| key[i] = try orm.types.encode(arena, @field(self.row, f));
            if (cols == .all) return runExec(plan, self, db, arena, &key);
            const mask = try nullMask(E, arena, plan.spec.set, self.row, cols);
            if (std.mem.indexOfScalar(bool, mask, true) == null) return 0;
            return runPicked(plan, mask, self, db, arena, &key);
        }
    };
}

/// 按主键整行更新时写的列：主键、库生成的、规则填的（租户、版本、on_insert、on_update）、软删除列、只插入的列除外
fn updatable(comptime E: type) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (orm.columnFields(E)) |f| {
        if (orm.isKey(E, f) or orm.isGenerated(E, f) or insertFilled(E, f) or updateFilled(E, f) or isSoftDelete(E, f) or isInsertOnly(E, f)) continue;
        out = out ++ &[_][]const u8{f};
    }
    return out;
}

fn isInsertOnly(comptime E: type, comptime f: []const u8) bool {
    for (orm.tableOf(E).insert_only) |x| if (std.mem.eql(u8, x, f)) return true;
    return false;
}

/// set 的每一项写不写：按行里那个字段的值是不是 null
fn nullMask(comptime E: type, arena: std.mem.Allocator, comptime set: []const orm.WriteSpec.Assign, row: anytype, comptime cols: Columns) ![]bool {
    _ = E;
    const mask = try arena.alloc(bool, set.len);
    inline for (set, 0..) |s, i| {
        const v = orm.fieldAt(row, s.field);
        const is_null = if (@typeInfo(@TypeOf(v)) == .optional) v == null else false;
        mask[i] = if (cols == .not_null) !is_null else is_null;
    }
    return mask;
}

/// `update(E).entities(rows)`：逐行按主键更新（每行一条语句）；`.batch()` 合成一条
/// `UPDATE … SET 列 = u.列 FROM UNNEST(…) AS u WHERE 主键 = u.主键`（columns(.not_null) 时按写的列分组，一组一条）。
/// 要么全成要么全不成时放在事务里（db.begin()）
pub fn EntitiesUpdate(comptime E: type, comptime o: WriteOpts, comptime cols: Columns, comptime merged: bool) type {
    return struct {
        rows: []const E,
        const Self = @This();
        const versioned = orm.tableOf(E).version != null and o.version != .ignore;

        /// 合成一条语句（按写的列分组时一组一条）
        pub fn batch(self: Self) EntitiesUpdate(E, o, cols, true) {
            return .{ .rows = self.rows };
        }

        /// 只写值不是 null 的列（`.not_null`）或只写是 null 的（`.null`）
        pub fn columns(self: Self, comptime c: Columns) EntitiesUpdate(E, o, c, merged) {
            return .{ .rows = self.rows };
        }

        /// 批量：set 的每列、主键、版本各是一个文字数组（rows 里每行一个元素）
        const plan: WritePlan = blk: {
            var lw: orm.Lower = .{};
            var keys: []const orm.WriteSpec.Assign = &.{};
            for (keyOf(E)) |f| keys = keys ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = lw.textList(&.{"rows"}, f) }};
            if (versioned) {
                const v = orm.tableOf(E).version.?.name;
                keys = keys ++ &[_]orm.WriteSpec.Assign{.{ .field = v, .e = lw.textList(&.{"rows"}, v) }};
            }
            var set: []const orm.WriteSpec.Assign = &.{};
            for (updatable(E)) |f| set = set ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = lw.textList(&.{"rows"}, f) }};
            break :blk .{
                .spec = .{ .kind = .update, .table = orm.tableOf(E), .set = set, .unnest = true, .unnest_keys = keys, .filters = o.filters, .bump_version = o.version != .ignore },
                .srcs = lw.srcs,
                .entity = E,
            };
        };

        /// 返回改到的总行数；有乐观锁时有行没改到是 error.VersionConflict
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            if (!merged) {
                var total: u64 = 0;
                for (self.rows) |row| total += try (EntityWrite(E, .update, o, cols){ .row = row }).execute(db, arena);
                return total;
            }
            if (self.rows.len == 0) return 0;
            if (comptime dialectOf(@TypeOf(db)) != .postgres) @compileError("entities(...).batch() is only supported on PostgreSQL");
            if (cols == .all) {
                const n = try runExec(plan, self, db, arena, &.{});
                if (versioned and n != self.rows.len) return error.VersionConflict;
                return n;
            }
            // 按写的列分组：同一组的行一条语句
            const groups = try groupByMask(E, arena, plan.spec.set, self.rows, cols);
            var total: u64 = 0;
            for (groups) |g| {
                if (std.mem.indexOfScalar(bool, g.mask, true) == null) continue;
                const n = try runPicked(plan, g.mask, .{ .rows = g.rows }, db, arena, &.{});
                if (versioned and n != g.rows.len) return error.VersionConflict;
                total += n;
            }
            return total;
        }
    };
}

/// 一组写同样几列的行
fn MaskGroup(comptime Row: type) type {
    return struct { mask: []bool, rows: []const Row };
}

/// 行按「写哪几列」分组，组按第一次出现的顺序
fn groupByMask(comptime Row: type, arena: std.mem.Allocator, comptime set: []const orm.WriteSpec.Assign, rows: []const Row, comptime cols: Columns) ![]MaskGroup(Row) {
    var groups: std.ArrayList(MaskGroup(Row)) = .empty;
    var members: std.ArrayList(std.ArrayList(Row)) = .empty;
    for (rows) |row| {
        const mask = try nullMask(Row, arena, set, row, cols);
        const at = for (groups.items, 0..) |g, i| {
            if (std.mem.eql(bool, g.mask, mask)) break i;
        } else blk: {
            try groups.append(arena, .{ .mask = mask, .rows = &.{} });
            try members.append(arena, .empty);
            break :blk groups.items.len - 1;
        };
        try members.items[at].append(arena, row);
    }
    for (groups.items, members.items) |*g, m| g.rows = m.items;
    return groups.items;
}

/// `update(E).changes(before, after)`：只写变了的列。按列的编码比较（时刻比微秒、JSON 比内容、小数比数值）；
/// 主键不能变（error.KeyChanged）；没有变化时 execute 不发语句返回 0，render 是 error.NothingChanged
pub fn Changes(comptime E: type, comptime A: type, comptime o: WriteOpts) type {
    return struct {
        before: E,
        after: A,
        const Self = @This();
        const versioned = orm.tableOf(E).version != null and o.version != .ignore;
        /// after 里要比的列：是整行时同 entity 的可写列，是表单时就是它的字段（主键另外核对）
        const candidates = blk: {
            if (A == E) break :blk updatable(E);
            var out: []const []const u8 = &.{};
            for (@typeInfo(A).@"struct".field_names) |f| {
                _ = orm.columnName(E, f);
                orm.checkOperand(@FieldType(E, f), Norm(@FieldType(A, f)), @typeName(E) ++ "." ++ f);
                if (!orm.isKey(E, f)) out = out ++ &[_][]const u8{f};
            }
            break :blk out;
        };

        const plan: WritePlan = blk: {
            var lw: orm.Lower = .{};
            var set: []const orm.WriteSpec.Assign = &.{};
            for (candidates) |f| set = set ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = lw.param(&.{ "after", f }) }};
            var where: []const orm.Expr = &.{};
            for (keyOf(E)) |f| where = where ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", f), lw.param(&.{ "before", f }))};
            if (versioned) {
                const v = orm.tableOf(E).version.?;
                where = where ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", v.name), lw.param(&.{ "before", v.name }))};
            }
            break :blk .{
                .spec = .{ .kind = .update, .table = orm.tableOf(E), .set = set, .where = where, .filters = o.filters, .bump_version = o.version != .ignore },
                .srcs = lw.srcs,
                .entity = E,
                .versioned = versioned,
            };
        };

        fn changed(self: Self, arena: std.mem.Allocator) ![]bool {
            inline for (comptime keyOf(E)) |f| if (@hasField(A, f)) {
                if (!valueEql(try orm.types.encode(arena, @field(self.before, f)), try orm.types.encode(arena, @field(self.after, f)))) return error.KeyChanged;
            };
            const mask = try arena.alloc(bool, candidates.len);
            inline for (candidates, 0..) |f, i| {
                const a = try orm.types.encode(arena, orm.fieldAt(self.before, f));
                const b = try orm.types.encode(arena, @as(orm.ColumnType(E, f), orm.fieldAt(self.after, f)));
                mask[i] = !valueEql(a, b);
            }
            return mask;
        }

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !planner.Statement {
            const mask = try self.changed(arena);
            if (std.mem.indexOfScalar(bool, mask, true) == null) return error.NothingChanged;
            return renderPicked(plan, mask, self, target, arena);
        }

        /// 返回改到的行数；没有变化时不发语句、是 0；有乐观锁且 before 的版本已经不是库里的是 error.VersionConflict
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            const mask = try self.changed(arena);
            if (std.mem.indexOfScalar(bool, mask, true) == null) return 0;
            const pk = comptime keyOf(E);
            var key: [pk.len]orm.Value = undefined;
            inline for (pk, 0..) |f, i| key[i] = try orm.types.encode(arena, @field(self.before, f));
            return runPicked(plan, mask, self, db, arena, &key);
        }
    };
}

/// 按值挑列的写入：plan 的 set 是全部候选，mask 标出这次写的；挑完的语句在运行期规划，
/// 参数值仍按 plan.srcs 取（没写的列的参数不进语句）。其余同 runExec
fn runPicked(comptime plan: WritePlan, mask: []const bool, args: anytype, db: anytype, arena: std.mem.Allocator, key: []const orm.Value) !u64 {
    comptime noWrites(@TypeOf(db));
    var picked: std.ArrayList([]const u8) = .empty;
    for (plan.spec.set, mask) |s, m| if (m) try picked.append(arena, s.field);
    const before = try beforeRows(plan, args, db, arena);
    const st = try renderPicked(plan, mask, args, db, arena);
    const n = try db.exec(arena, st.sql, st.params);
    if (plan.versioned and n == 0) return error.VersionConflict;
    try afterWrite(plan, db, arena, st, n, key, picked.items, before);
    return n;
}

fn renderPicked(comptime plan: WritePlan, mask: []const bool, args: anytype, target: anytype, arena: std.mem.Allocator) !planner.Statement {
    const T = @TypeOf(target);
    const on_dialect = T == @EnumLiteral() or T == planner.Dialect;
    const env: Env = comptime if (on_dialect) .{ .d = .postgres } else envOf(T);
    var spec = plan.spec;
    spec.filters = comptime plan.spec.filters.both(env.filters);
    spec.params = plan.srcs.len;
    var set: std.ArrayList(orm.WriteSpec.Assign) = .empty;
    for (plan.spec.set, mask) |s, m| if (m) try set.append(arena, s);
    spec.set = set.items;
    var diag: Diag = .{};
    const d: planner.Dialect = if (on_dialect) target else env.d;
    const t = planner.planWrite(arena, spec, d, &diag) catch |err| switch (err) {
        error.InvalidQuery => {
            std.log.warn("basalt: cannot plan the write: {f}", .{diag});
            return error.InvalidWrite;
        },
        else => |e| return e,
    };
    const ctx = if (on_dialect) struct {}{} else ctxOf(target);
    if (comptime plan.spec.batch) {
        // 规则的值每行算一次（同上）
        const rows = try arena.alloc([]const orm.Value, args.v.len);
        for (rows, args.v) |*r, row| {
            const base = try values(arena, plan.srcs, .{ .v = row });
            r.* = try concat(arena, orm.Value, &base, try ctxByNames(arena, plan.entity, t.ctx, ctx));
        }
        return planner.renderRows(arena, t, rows);
    }
    const extra = try ctxByNames(arena, plan.entity, t.ctx, ctx);
    const base = try values(arena, plan.srcs, args);
    return planner.render(arena, t, try concat(arena, orm.Value, &base, extra));
}

/// 运行期规划的语句要的规则 / 上下文参数：名字在运行期才知道，候选是实体上的规则函数和上下文的字段
fn ctxByNames(arena: std.mem.Allocator, comptime E: type, names: []const []const u8, ctx: anytype) ![]const orm.Value {
    const out = try arena.alloc(orm.Value, names.len);
    for (names, out) |name, *v| v.* = try valueByName(arena, E, name, ctx);
    return out;
}

fn valueByName(arena: std.mem.Allocator, comptime E: type, name: []const u8, ctx: anytype) !orm.Value {
    inline for (comptime ruleNames(E)) |rn| if (std.mem.eql(u8, name, rn)) return ruleValue(arena, E, rn, ctx);
    inline for (@typeInfo(@TypeOf(ctx)).@"struct".field_names) |f| if (std.mem.eql(u8, name, f)) return orm.types.encode(arena, @field(ctx, f));
    return error.MissingContext;
}

/// 实体上的规则函数（`@on_insert.字段`、`@optimistic_lock.next` …）
fn ruleNames(comptime E: type) []const []const u8 {
    const t = orm.tableOf(E);
    var out: []const []const u8 = &.{};
    for (t.on_insert ++ t.on_update ++ t.on_delete) |a| if (a.value == .ext and a.value.ext[0] == '@') {
        out = out ++ &[_][]const u8{a.value.ext};
    };
    if (t.version_rule) |r| out = out ++ &[_][]const u8{ r.initial.ext, r.next.ext };
    return out;
}

/// insert 时由规则填的列：租户、版本、on_insert
fn insertFilled(comptime E: type, comptime f: []const u8) bool {
    const t = orm.tableOf(E);
    if (t.tenant) |x| if (std.mem.eql(u8, x.name, f)) return true;
    if (t.version) |x| if (std.mem.eql(u8, x.name, f)) return true;
    for (t.on_insert) |x| if (std.mem.eql(u8, x.field, f)) return true;
    return false;
}

/// 软删除列只由 delete 写（按主键整行更新不碰它，免得把删掉的行改回来）
fn isSoftDelete(comptime E: type, comptime f: []const u8) bool {
    return @hasDecl(E, "soft_delete") and std.mem.eql(u8, E.soft_delete, f);
}

/// update 时由规则填的列：on_update
fn updateFilled(comptime E: type, comptime f: []const u8) bool {
    for (orm.tableOf(E).on_update) |x| if (std.mem.eql(u8, x.field, f)) return true;
    return false;
}

/// set / values 的一项：普通值是参数，操作数（`u.age.plus(1)`）是表达式。列名、类型写错都是编译错误。
fn assigns(comptime E: type, comptime V: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.WriteSpec.Assign {
    var out: []const orm.WriteSpec.Assign = &.{};
    for (@typeInfo(V).@"struct".field_names) |f| {
        // 传整个实体时不写库生成的列（自增主键）和规则填的列（租户、版本、on_insert）
        if (V == E and (orm.isGenerated(E, f) or insertFilled(E, f))) continue;
        if (orm.ddl.isDbGenerated(E, f)) @compileError(@typeName(E) ++ "." ++ f ++ " is generated by the database (db_generated); it cannot be written");
        const F = @FieldType(V, f);
        const s = deeper(src, &.{f});
        if (orm.isEmbedded(E, f)) {
            out = out ++ embedAssigns(@FieldType(E, f), F, f, s, @typeName(E) ++ "." ++ f, lw);
            continue;
        }
        _ = orm.columnName(E, f);
        const e = if (isOperand(F)) blk: {
            orm.checkOperand(@FieldType(E, f), F.ColType, @typeName(E) ++ "." ++ f);
            break :blk F.operand(s, lw);
        } else blk: {
            if (F != @TypeOf(null)) orm.checkOperand(@FieldType(E, f), F, @typeName(E) ++ "." ++ f);
            break :blk lw.param(s);
        };
        out = out ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = e }};
    }
    return out;
}

/// 值对象的一项：给了的子字段各写一列（可以只给几项、再嵌一层）；null 是它的每一列都写 NULL
fn embedAssigns(comptime S: type, comptime F: type, comptime name: []const u8, comptime src: []const []const u8, comptime what: []const u8, comptime lw: *orm.Lower) []const orm.WriteSpec.Assign {
    var out: []const orm.WriteSpec.Assign = &.{};
    if (F == @TypeOf(null)) {
        for (orm.columnFields(S)) |c| {
            if (@typeInfo(orm.ColumnType(S, c)) != .optional) @compileError(what ++ " = null: its column '" ++ c ++ "' is not nullable");
            out = out ++ &[_]orm.WriteSpec.Assign{.{ .field = name ++ "__" ++ c, .e = .{ .lit = "NULL" } }};
        }
        return out;
    }
    if (@typeInfo(F) != .@"struct" or isOperand(F)) @compileError(what ++ " is an embedded value object; give a struct with some of its fields (or null), e.g. .{ ." ++ @typeInfo(S).@"struct".field_names[0] ++ " = … }");
    for (@typeInfo(F).@"struct".field_names) |g| {
        if (!@hasField(S, g)) @compileError(what ++ ": " ++ @typeName(S) ++ " has no field '" ++ g ++ "'");
        const G = @FieldType(F, g);
        const s = deeper(src, &.{g});
        if (orm.isEmbedded(S, g)) {
            out = out ++ embedAssigns(@FieldType(S, g), G, name ++ "__" ++ g, s, what ++ "." ++ g, lw);
            continue;
        }
        const T = @FieldType(S, g);
        const e = if (isOperand(G)) blk: {
            orm.checkOperand(T, G.ColType, what ++ "." ++ g);
            break :blk G.operand(s, lw);
        } else blk: {
            if (G != @TypeOf(null)) orm.checkOperand(T, G, what ++ "." ++ g);
            break :blk lw.param(s);
        };
        out = out ++ &[_]orm.WriteSpec.Assign{.{ .field = name ++ "__" ++ g, .e = e }};
    }
    return out;
}

pub fn insert(comptime E: type) Insert(E, struct {}, void, .{}, .all) {
    return .{ .v = .{}, .c = {} };
}

/// 多行 insert 达到这么多行时改成 UNNEST（一条语句、每列一个数组参数，没有参数个数的上限），少于它照旧写 VALUES
pub const bulk_rows = 100;

/// V：values 给的值——一行（结构体，可以是整个实体）或多行（切片）；C：ON CONFLICT 子句（void 是没有）；F：关掉的过滤条件；
/// cols：写哪些列（见 Columns）。规则填的列（租户、版本、on_insert）values 里没给就按规则填；传整个实体时总是按规则填。
pub fn Insert(comptime E: type, comptime V: type, comptime C: type, comptime F: orm.Filters, comptime cols: Columns) type {
    return struct {
        v: V,
        c: C,
        const Self = @This();
        pub const Entity = E;
        /// 一行的类型；多行时是切片的元素类型
        const Row = RowOf(V);
        const batch = Row != V;

        /// 一行：`.{ .name = … }` 或整个实体（不写自增列）；多行：切片，写成一条 `VALUES (…), (…)`
        /// （达到 bulk_rows 行时是 `INSERT … SELECT … FROM UNNEST(…)`）
        pub fn values(self: Self, v: anytype) Insert(E, @TypeOf(v), C, F, cols) {
            return .{ .v = v, .c = self.c };
        }

        /// 只写值不是 null 的列（`.not_null`，库里的默认值生效）；多行时按写的列分组，一组一条语句
        pub fn columns(self: Self, comptime c: Columns) Insert(E, V, C, F, c) {
            return .{ .v = self.v, .c = self.c };
        }

        /// upsert：这几列（主键或唯一约束）冲突时，接 ignore() 什么都不做，或 merge(…) 用这次的值覆盖那几列
        pub fn onConflict(self: Self, keys: anytype) OnConflict(E, V, @TypeOf(keys), F, cols) {
            return .{ .v = self.v, .keys = keys };
        }

        /// merge 之后：只在条件成立时覆盖（PG 的 `DO UPDATE … WHERE`）。根表的列是现有的行，
        /// `chain.excluded(列)` 是这次要插入的值：`.onlyIf(.{u.age.lt(chain.excluded(u.age))})`
        pub fn onlyIf(self: Self, conds: anytype) Insert(E, V, UpsertIf(C, @TypeOf(conds)), F, cols) {
            if (C == void or !@hasDecl(C, "merging") or !C.merging) @compileError("onlyIf(...) follows onConflict(...).merge(...)");
            return .{ .v = self.v, .c = .{ .cond = conds } };
        }

        /// 关掉一个过滤条件：`.without(.tenant)` 租户列不从上下文填，values 里可以自己写
        pub fn without(self: Self, comptime f: orm.Filter) Insert(E, V, C, F.off(f), cols) {
            return .{ .v = self.v, .c = self.c };
        }

        /// INSERT … SELECT：列是查询结果的字段（同名的列），数据不离开库；不加规则填的列
        pub fn fromQuery(_: Self, q: anytype) InsertFrom(E, @TypeOf(q), F) {
            return .{ .q = q };
        }

        /// 返回插入的行的这几列（T 的字段是列名；整行写实体本身）
        pub fn returning(self: Self, comptime T: type) Returning(Self, T) {
            return .{ .q = self };
        }

        /// 有 id 列时带 RETURNING id（returnId / returnIds 和 render 用）；execute 用不带的；returnEntity 返回整行
        const plan = planFor(if (@hasField(E, "id")) &.{"id"} else &.{});
        const plain = planFor(&.{});
        const whole = planFor(orm.columnFields(E));

        fn planFor(comptime returning_fields: []const []const u8) WritePlan {
            var lw: orm.Lower = .{};
            const set = assigns(E, Row, &.{"v"}, &lw);
            if (set.len == 0) @compileError("insert(" ++ @typeName(E) ++ "): values(...) sets no columns");
            return .{ .spec = .{
                .kind = .insert,
                .table = orm.tableOf(E),
                .set = set,
                .conflict = if (C == void) null else C.spec(E, Row, &lw),
                .returning = returning_fields,
                .batch = batch,
                .filters = F,
            }, .srcs = lw.srcs, .entity = E };
        }

        /// 多行的 UNNEST 写法：每列一个文字数组参数。values 里有表达式（不是值）的列时没有这种写法；
        /// 有 on_insert 的函数规则时也没有（UNNEST 里规则的值是一个参数，每行一样；要每行算一次的走 VALUES）
        const bulk_ok = batch and blk: {
            for (@typeInfo(Row).@"struct".field_names) |f| if (isOperand(@FieldType(Row, f))) break :blk false;
            for (orm.tableOf(E).on_insert) |a| if (a.value == .ext and a.value.ext[0] == '@') break :blk false;
            break :blk C == void or !@hasDecl(C, "has_cond");
        };
        fn bulkFor(comptime returning_fields: []const []const u8) WritePlan {
            // 列和 VALUES 的写法一样（同一组规则），值换成每列一个文字数组
            var tmp: orm.Lower = .{};
            var lw2: orm.Lower = .{};
            var set: []const orm.WriteSpec.Assign = &.{};
            for (assigns(E, Row, &.{"v"}, &tmp)) |s| set = set ++ &[_]orm.WriteSpec.Assign{.{ .field = s.field, .e = lw2.textList(&.{"v"}, s.field) }};
            return .{ .spec = .{
                .kind = .insert,
                .table = orm.tableOf(E),
                .set = set,
                .conflict = if (C == void) null else C.spec(E, Row, &lw2),
                .returning = returning_fields,
                .unnest = true,
                .filters = F,
            }, .srcs = lw2.srcs, .entity = E };
        }

        /// 这次用哪个模板：多行且够多时是 UNNEST（PG）
        fn useBulk(self: Self, comptime Db: type) bool {
            if (comptime !bulk_ok or dialectOf(Db) != .postgres) return false;
            return self.v.len >= bulk_rows;
        }

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !planner.Statement {
            if (cols != .all) {
                if (batch) @compileError("render: a multi-row insert with columns(...) can be several statements; use execute");
                return renderPicked(plain, try nullMask(E, arena, plain.spec.set, self.v, cols), self, target, arena);
            }
            if (comptime bulk_ok and @TypeOf(target) != @EnumLiteral() and @TypeOf(target) != planner.Dialect) {
                if (self.useBulk(@TypeOf(target))) return renderTo(comptime bulkFor(plan.spec.returning), target, self, arena);
            }
            return renderTo(plan, target, self, arena);
        }

        /// 插入，返回插入的行数（upsert 的 ignore 撞上冲突时是 0；多行但切片是空的时不发语句，是 0）
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            if (batch and self.v.len == 0) return 0;
            if (cols != .all) {
                if (!batch) return runPicked(plain, try nullMask(E, arena, plain.spec.set, self.v, cols), self, db, arena, &.{});
                // 按写的列分组，一组一条（组里够多行时是 UNNEST）
                var total: u64 = 0;
                for (try groupByMask(Row, arena, plain.spec.set, self.v, cols)) |g| {
                    const args = Insert(E, []const Row, C, F, cols){ .v = g.rows, .c = self.c };
                    total += if (comptime bulk_ok) (if (args.useBulk(@TypeOf(db)))
                        try runPicked(comptime bulkFor(&.{}), g.mask, args, db, arena, &.{})
                    else
                        try runPicked(plain, g.mask, args, db, arena, &.{})) else try runPicked(plain, g.mask, args, db, arena, &.{});
                }
                return total;
            }
            if (comptime bulk_ok) if (self.useBulk(@TypeOf(db))) return runExec(comptime bulkFor(&.{}), self, db, arena, &.{});
            return runExec(plain, self, db, arena, &.{});
        }

        /// 插入一行，返回新行的 id（PG 用 RETURNING）。没有插入（upsert 的 ignore 撞上冲突）是 error.NotInserted
        pub fn returnId(self: Self, db: anytype, arena: std.mem.Allocator) !i64 {
            if (batch) @compileError("returnId inserts one row; use returnIds for a slice of rows");
            if (cols != .all) @compileError("returnId with columns(...) is not supported");
            requireReturning(E, @TypeOf(db), "returnId");
            const rows = try runWriteRows(plan, self, db, arena);
            if (rows.len == 0) return error.NotInserted;
            return orm.fromValue(i64, arena, rows[0][0]);
        }

        /// 插入多行，按顺序返回新行的 id（结果在 arena 里）。upsert 的 ignore 撞上冲突的行没有 id，结果会短一些
        pub fn returnIds(self: Self, db: anytype, arena: std.mem.Allocator) ![]i64 {
            if (!batch) @compileError("returnIds inserts a slice of rows; use returnId for one row");
            if (cols != .all) @compileError("returnIds with columns(...) is not supported");
            requireReturning(E, @TypeOf(db), "returnIds");
            if (self.v.len == 0) return &.{};
            const rows = if (comptime bulk_ok) (if (self.useBulk(@TypeOf(db))) try runWriteRows(comptime bulkFor(plan.spec.returning), self, db, arena) else try runWriteRows(plan, self, db, arena)) else try runWriteRows(plan, self, db, arena);
            const ids = try arena.alloc(i64, rows.len);
            for (ids, rows) |*id, row| id.* = try orm.fromValue(i64, arena, row[0]);
            return ids;
        }

        /// 插入一行，返回库里的整行（含自增主键和库里的默认值，PG 用 RETURNING）；字符串在 arena 里
        pub fn returnEntity(self: Self, db: anytype, arena: std.mem.Allocator) !E {
            if (batch) @compileError("returnEntity inserts one row");
            if (comptime dialectOf(@TypeOf(db)) != .postgres) @compileError("returnEntity is only supported on PostgreSQL");
            const rows = try runWriteRows(whole, self, db, arena);
            if (rows.len == 0) return error.NotInserted;
            return decode(E, comptime whole.template(envOf(@TypeOf(db))).columns, "", &.{}, rows[0], arena);
        }
    };
}

/// `insert(E).fromQuery(q)`：INSERT … SELECT。列是 q 的结果类型的字段（目标表没有的列是编译错误）
pub fn InsertFrom(comptime E: type, comptime Q: type, comptime F: orm.Filters) type {
    return struct {
        q: Q,
        const plan: WritePlan = blk: {
            if (!isQuery(Q)) @compileError("fromQuery takes a query, e.g. chain.from(Post).select(T, .{…})");
            var lw: orm.Lower = .{};
            var set: []const orm.WriteSpec.Assign = &.{};
            for (@typeInfo(Q.Row).@"struct".field_names) |f| {
                if (!@hasField(E, f)) @compileError(@typeName(E) ++ " has no column '" ++ f ++ "' (it is selected by the query given to fromQuery)");
                set = set ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = .{ .lit = "" } }};
            }
            const sub = Q.subquerySpec(&.{"q"}, &lw);
            break :blk .{ .spec = .{ .kind = .insert, .table = orm.tableOf(E), .set = set, .from_query = orm.box(orm.SelectSpec, sub), .filters = F }, .srcs = lw.srcs, .entity = E };
        };

        pub fn render(self: @This(), target: anytype, arena: std.mem.Allocator) !planner.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 插入，返回插入的行数
        pub fn execute(self: @This(), db: anytype, arena: std.mem.Allocator) !u64 {
            return runExec(plan, self, db, arena, &.{});
        }
    };
}

/// upsert 的 onlyIf 里「这次要插入的值」（PG 的 EXCLUDED.列）：`u.age.lt(chain.excluded(u.age))`
pub fn excluded(c: anytype) Excluded(@TypeOf(c)) {
    return .{};
}

pub fn Excluded(comptime C: type) type {
    return struct {
        pub const ColType = C.ColType;
        pub const what = "excluded";
        pub fn operand(comptime _: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const e = C.operand(&.{}, lw);
            if (e != .col or e.col.scope.len != 0 or e.col.path.len != 0) @compileError("excluded(...) takes a column of the inserted table");
            return orm.col(orm.excluded_scope, "", e.col.field);
        }
    };
}

/// values 给的是切片（或指向数组的指针）时是多行，一行的类型是元素
fn RowOf(comptime V: type) type {
    return switch (@typeInfo(V)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child,
            .one => if (@typeInfo(p.child) == .array) @typeInfo(p.child).array.child else V,
            else => V,
        },
        else => V,
    };
}

fn requireReturning(comptime E: type, comptime Db: type, comptime what: []const u8) void {
    if (!@hasField(E, "id")) @compileError(what ++ ": " ++ @typeName(E) ++ " has no id column");
    if (comptime dialectOf(Db) != .postgres) @compileError(what ++ " is only supported on PostgreSQL (MySQL needs the driver's last insert id)");
}

pub fn OnConflict(comptime E: type, comptime V: type, comptime K: type, comptime F: orm.Filters, comptime cols: Columns) type {
    return struct {
        v: V,
        keys: K,
        const Self = @This();

        /// ON CONFLICT (…) DO NOTHING
        pub fn ignore(self: Self) Insert(E, V, Upsert(K, void), F, cols) {
            return .{ .v = self.v, .c = .{} };
        }

        /// ON CONFLICT (…) DO UPDATE SET 列 = EXCLUDED.列：这几列用这次要插入的值覆盖；`merge(.{})` 是插入的列除了冲突列都覆盖；
        /// 接 `.onlyIf(.{…})` 是只在条件成立时覆盖
        pub fn merge(self: Self, cols_: anytype) Insert(E, V, Upsert(K, @TypeOf(cols_)), F, cols) {
            return .{ .v = self.v, .c = .{} };
        }
    };
}

/// 冲突列和要覆盖的列都在类型里（引用是零大小的，不占值）；U 是 void 时 DO NOTHING
fn Upsert(comptime K: type, comptime U: type) type {
    return struct {
        pub const merging = U != void;
        pub const Keys = K;
        pub const Merge = U;

        fn spec(comptime E: type, comptime V: type, comptime _: *orm.Lower) orm.WriteSpec.Conflict {
            return conflictSpec(E, V, K, U);
        }
    };
}

/// merge 之后加了 onlyIf 的条件（条件的值在 c.cond 里）
fn UpsertIf(comptime U: type, comptime Cond: type) type {
    return struct {
        cond: Cond,
        pub const has_cond = true;

        fn spec(comptime E: type, comptime V: type, comptime lw: *orm.Lower) orm.WriteSpec.Conflict {
            var cf = conflictSpec(E, V, U.Keys, U.Merge);
            cf.where = lowerAll(Cond, &.{ "c", "cond" }, lw);
            if (cf.where.len == 0) @compileError("onlyIf(...) needs a condition");
            return cf;
        }
    };
}

/// 值里有这一列（值对象里的列是 `address__city`）
fn hasPath(comptime T: type, comptime f: []const u8) bool {
    if (@hasField(T, f)) return true;
    const i = std.mem.find(u8, f, "__") orelse return false;
    if (!@hasField(T, f[0..i])) return false;
    const S = @FieldType(T, f[0..i]);
    return @typeInfo(S) == .@"struct" and hasPath(S, f[i + 2 ..]);
}

fn conflictSpec(comptime E: type, comptime V: type, comptime K: type, comptime U: type) orm.WriteSpec.Conflict {
    const keys = rootFields(E, K, "onConflict");
    if (keys.len == 0) @compileError("onConflict needs the conflicting columns, e.g. .{u.email}");
    if (U == void) return .{ .keys = keys, .update = null };
    // merge(.{})：这次插入的列除了冲突列都覆盖
    const merged = if (@typeInfo(U).@"struct".field_names.len == 0) mergeAll(E, V, keys) else rootFields(E, U, "merge");
    for (merged) |f| {
        if (!hasPath(RowOf(V), f)) @compileError("merge: column '" ++ f ++ "' is not in values(...)");
        for (keys) |k| if (std.mem.eql(u8, k, f)) @compileError("merge: column '" ++ f ++ "' is the conflict key");
    }
    return .{ .keys = keys, .update = merged };
}

/// merge(.{}) 要覆盖的列：values 给的列（传整个实体时不含库生成的列）去掉冲突列
fn mergeAll(comptime E: type, comptime V: type, comptime keys: []const []const u8) []const []const u8 {
    const Row = RowOf(V);
    var out: []const []const u8 = &.{};
    for (@typeInfo(Row).@"struct".field_names) |name| {
        if (Row == E and orm.isGenerated(E, name)) continue;
        // 值对象是给了的那几列
        var tmp: orm.Lower = .{};
        const given: []const []const u8 = if (orm.isEmbedded(E, name)) blk: {
            var cols: []const []const u8 = &.{};
            for (embedAssigns(@FieldType(E, name), @FieldType(Row, name), name, &.{}, name, &tmp)) |a| cols = cols ++ &[_][]const u8{a.field};
            break :blk cols;
        } else &.{name};
        for (given) |f| {
            const is_key = for (keys) |k| {
                if (std.mem.eql(u8, k, f)) break true;
            } else false;
            if (!is_key) out = out ++ &[_][]const u8{f};
        }
    }
    if (out.len == 0) @compileError("merge(.{}): values(...) has no column besides the conflict key; use ignore()");
    return out;
}

/// 一组列引用 → 根表的字段名（不能是导航上的列）
fn rootFields(comptime E: type, comptime T: type, comptime what: []const u8) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (@typeInfo(T).@"struct".field_names) |i| {
        const F = @FieldType(T, i);
        var lw: orm.Lower = .{};
        const e = if (isOperand(F)) F.operand(&.{}, &lw) else @compileError(what ++ " takes columns of " ++ @typeName(E) ++ ", e.g. .{u.email}");
        if (e != .col or e.col.scope.len != 0 or e.col.path.len != 0) @compileError(what ++ " takes columns of " ++ @typeName(E) ++ ", not navigations or expressions");
        _ = orm.columnName(E, e.col.field);
        out = out ++ &[_][]const u8{e.col.field};
    }
    return out;
}

pub fn update(comptime E: type) Update(E, struct {}, Empty, .{}) {
    return .{ .v = .{}, .w = .{}, .o = {}, .lim = {}, .exp = {}, .ver = {} };
}

/// update / delete 的开关：关掉的过滤条件、orderBy 的元组类型（void 是没有）、有没有 limit、expectRows、
/// 版本怎么用（auto：更新时换成下一个；ignore：不换也不比；given：withVersion 给了当前版本，条件带上它）、明确的物理删除
pub const WriteOpts = struct {
    filters: orm.Filters = .{},
    order: type = void,
    limited: bool = false,
    expect: bool = false,
    version: enum { auto, ignore, given } = .auto,
    hard: bool = false,
};

/// expectRows 的参数：改 / 删到的行数不是 n 时返回 err（在事务里调用方回滚）
pub const ExpectRows = struct { n: u64, err: anyerror };

fn OrderField(comptime o: WriteOpts) type {
    return if (o.order == void) void else o.order;
}

fn VersionField(comptime E: type, comptime o: WriteOpts) type {
    return if (o.version == .given) orm.Unwrap(@FieldType(E, orm.tableOf(E).version.?.name)) else void;
}

/// update / delete 共用的部分：条件、排序、条数、版本条件降成 IR
fn writeConds(comptime E: type, comptime W: type, comptime o: WriteOpts, comptime lw: *orm.Lower, comptime spec: *orm.WriteSpec) void {
    var conds = lowerAll(W, &.{"w"}, lw);
    if (o.version == .given) {
        const v = orm.tableOf(E).version.?;
        conds = conds ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", v.name), lw.param(&.{"ver"}))};
    }
    spec.where = conds;
    if (o.order != void) spec.order_by = lowerOrder(o.order, &.{"o"}, lw);
    if (o.limited) spec.limit = lw.param(&.{"lim"});
    spec.bump_version = o.version != .ignore;
}

/// on_update 的列 set 里没给就按规则填，版本列换成下一个；条件之外还有实体声明的过滤条件（不算作条件）。
/// set / 条件里可以有多对一导航（按主键自连接）；orderBy + limit 是分批更新
pub fn Update(comptime E: type, comptime V: type, comptime W: type, comptime o: WriteOpts) type {
    return struct {
        v: V,
        w: W,
        o: OrderField(o),
        lim: if (o.limited) u32 else void,
        exp: if (o.expect) ExpectRows else void,
        ver: VersionField(E, o),
        const Self = @This();
        pub const Entity = E;

        fn rebuild(self: Self, comptime Q: type, over: anytype) Q {
            var out: Q = undefined;
            inline for (.{ "v", "w", "o", "lim", "exp", "ver" }) |f| {
                if (@hasField(@TypeOf(over), f)) {
                    @field(out, f) = @field(over, f);
                } else if (@FieldType(Q, f) == @FieldType(Self, f)) {
                    @field(out, f) = @field(self, f);
                } else @field(out, f) = undefined;
            }
            return out;
        }

        pub fn set(self: Self, v: anytype) Update(E, @TypeOf(v), W, o) {
            return self.rebuild(Update(E, @TypeOf(v), W, o), .{ .v = v });
        }

        pub fn where(self: Self, conds: anytype) Update(E, V, struct { W, @TypeOf(conds) }, o) {
            return self.rebuild(Update(E, V, struct { W, @TypeOf(conds) }, o), .{ .w = .{ self.w, conds } });
        }

        /// 明确要改整张表（没有条件也没写 all() 是 error.UnconditionalWrite）；实体声明的过滤条件照样加
        pub fn all(self: Self) Update(E, V, struct { W, WholeTable }, o) {
            return self.rebuild(Update(E, V, struct { W, WholeTable }, o), .{ .w = .{ self.w, WholeTable{} } });
        }

        /// 分批更新的顺序（接 limit）
        pub fn orderBy(self: Self, items: anytype) Update(E, V, W, withWrite(o, .{ .order = @TypeOf(items) })) {
            return self.rebuild(Update(E, V, W, withWrite(o, .{ .order = @TypeOf(items) })), .{ .o = items });
        }

        /// 只改前 n 行（按 orderBy）：`WHERE 主键 IN (SELECT 主键 … ORDER BY … LIMIT n)`
        pub fn limit(self: Self, n: u32) Update(E, V, W, withWrite(o, .{ .limited = true })) {
            return self.rebuild(Update(E, V, W, withWrite(o, .{ .limited = true })), .{ .lim = n });
        }

        /// 改到的行数不是 n 时 execute 返回 err（在事务里就是整个事务回滚）
        pub fn expectRows(self: Self, n: u64, err: anyerror) Update(E, V, W, withWrite(o, .{ .expect = true })) {
            return self.rebuild(Update(E, V, W, withWrite(o, .{ .expect = true })), .{ .exp = ExpectRows{ .n = n, .err = err } });
        }

        /// 不换版本（乐观锁的列保持不变）
        pub fn ignoreVersion(self: Self) Update(E, V, W, withWrite(o, .{ .version = .ignore })) {
            return self.rebuild(Update(E, V, W, withWrite(o, .{ .version = .ignore })), .{});
        }

        /// 当前版本是 v：条件带上它、写入下一个版本；改到 0 行是 error.VersionConflict
        pub fn withVersion(self: Self, v: VersionArg(E)) Update(E, V, W, withWrite(o, .{ .version = .given })) {
            return self.rebuild(Update(E, V, W, withWrite(o, .{ .version = .given })), .{ .ver = v });
        }

        /// 关掉一个过滤条件（`.without(.tenant)`、`.without(.soft_delete)`）
        pub fn without(self: Self, comptime f: orm.Filter) Update(E, V, W, withWrite(o, .{ .filters = o.filters.off(f) })) {
            return self.rebuild(Update(E, V, W, withWrite(o, .{ .filters = o.filters.off(f) })), .{});
        }

        /// 按主键整行更新：改主键以外的列（库生成的列、租户列、on_insert 的列、只插入的列不改）；有乐观锁时带版本条件
        pub fn entity(_: Self, row: E) EntityWrite(E, .update, o, .all) {
            return .{ .row = row };
        }

        /// 按主键逐行更新；`.batch()` 合成一条语句
        pub fn entities(_: Self, rows: []const E) EntitiesUpdate(E, o, .all, false) {
            return .{ .rows = rows };
        }

        /// 差异更新：只写 after 和 before 不一样的列（after 是整行，或只有表单提交的几项）；按 before 的主键定位，
        /// 有乐观锁时按 before 的版本，写入下一个版本。没有变化时不发语句
        pub fn changes(_: Self, before: E, after: anytype) Changes(E, @TypeOf(after), o) {
            return .{ .before = before, .after = after };
        }

        /// 返回改到的行的这几列（T 的字段是列名；整行写实体本身）
        pub fn returning(self: Self, comptime T: type) Returning(Self, T) {
            return .{ .q = self };
        }

        fn planFor(comptime returning_fields: []const []const u8) WritePlan {
            var lw: orm.Lower = .{};
            var spec: orm.WriteSpec = .{ .kind = .update, .table = orm.tableOf(E), .filters = o.filters, .returning = returning_fields };
            spec.set = assigns(E, V, &.{"v"}, &lw);
            writeConds(E, W, o, &lw, &spec);
            return .{ .spec = spec, .srcs = lw.srcs, .entity = E, .versioned = o.version == .given };
        }
        const plan = planFor(&.{});

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !planner.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 更新，返回改到的行数；条件全被跳过时是 error.UnconditionalWrite，不发语句
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            const n = try runExec(plan, self, db, arena, &.{});
            if (o.expect and n != self.exp.n) return self.exp.err;
            return n;
        }
    };
}

fn withWrite(comptime o: WriteOpts, comptime changes: anytype) WriteOpts {
    var out = o;
    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |f| @field(out, f) = @field(changes, f);
    return out;
}

/// withVersion 的参数：版本列的类型（没有版本列是编译错误）
fn VersionArg(comptime E: type) type {
    const v = orm.tableOf(E).version orelse @compileError(@typeName(E) ++ " has no version column (declare `pub const optimistic_lock = .version;`)");
    return orm.Unwrap(@FieldType(E, v.name));
}

/// returning(T)：写入带 RETURNING，结果按 T 解码（PG）
pub fn Returning(comptime Q: type, comptime T: type) type {
    return struct {
        q: Q,
        const fields = blk: {
            var out: []const []const u8 = &.{};
            for (@typeInfo(T).@"struct".field_names) |f| {
                // 值对象是它的每一列（解码时拼回结构体）
                if (orm.isEmbedded(Q.Entity, f)) {
                    for (orm.columnFields(@FieldType(Q.Entity, f))) |sub| out = out ++ &[_][]const u8{f ++ "__" ++ sub};
                    continue;
                }
                _ = orm.columnName(Q.Entity, f);
                out = out ++ &[_][]const u8{f};
            }
            break :blk out;
        };
        const plan = Q.planFor(fields);

        pub fn render(self: @This(), target: anytype, arena: std.mem.Allocator) !planner.Statement {
            return renderTo(plan, target, self.q, arena);
        }

        /// 写入，返回写到的行（字符串在 arena 里）
        pub fn execute(self: @This(), db: anytype, arena: std.mem.Allocator) ![]T {
            if (comptime dialectOf(@TypeOf(db)) != .postgres) @compileError("returning(...) is only supported on PostgreSQL");
            if (@hasDecl(Q, "guard")) Q.guard(@TypeOf(db));
            const rows = try runWriteRows(plan, self.q, db, arena);
            const columns = comptime plan.template(envOf(@TypeOf(db))).columns;
            const out = try arena.alloc(T, rows.len);
            for (out, rows) |*x, row| x.* = try decode(T, columns, "", &.{}, row, arena);
            return out;
        }
    };
}

/// update / delete 的 all()：一条恒真的条件（算作「有条件」）
const WholeTable = struct {
    pub fn lower(comptime _: []const []const u8, comptime _: *orm.Lower) orm.Expr {
        return .{ .lit = "TRUE" };
    }
};

pub fn delete(comptime E: type) Delete(E, Empty, .{}) {
    return .{ .w = .{}, .o = {}, .lim = {}, .exp = {}, .ver = {} };
}

/// 有软删除列的实体：改写成把它设成「删了」的 UPDATE（已经删掉的行不再改，on_delete 的列一并写），hardDelete() 才是物理删除。
/// 条件里可以有多对一导航（`EXISTS (SELECT 1 FROM 同一张表 … WHERE 主键相等 …)`）；orderBy + limit 是分批删除
pub fn Delete(comptime E: type, comptime W: type, comptime o: WriteOpts) type {
    return struct {
        w: W,
        o: OrderField(o),
        lim: if (o.limited) u32 else void,
        exp: if (o.expect) ExpectRows else void,
        ver: VersionField(E, o),
        const Self = @This();
        pub const Entity = E;

        fn rebuild(self: Self, comptime Q: type, over: anytype) Q {
            var out: Q = undefined;
            inline for (.{ "w", "o", "lim", "exp", "ver" }) |f| {
                if (@hasField(@TypeOf(over), f)) {
                    @field(out, f) = @field(over, f);
                } else if (@FieldType(Q, f) == @FieldType(Self, f)) {
                    @field(out, f) = @field(self, f);
                } else @field(out, f) = undefined;
            }
            return out;
        }

        pub fn where(self: Self, conds: anytype) Delete(E, struct { W, @TypeOf(conds) }, o) {
            return self.rebuild(Delete(E, struct { W, @TypeOf(conds) }, o), .{ .w = .{ self.w, conds } });
        }

        /// 明确要删整张表（没有条件也没写 all() 是 error.UnconditionalWrite）；软删除、租户等过滤条件照样加
        pub fn all(self: Self) Delete(E, struct { W, WholeTable }, o) {
            return self.rebuild(Delete(E, struct { W, WholeTable }, o), .{ .w = .{ self.w, WholeTable{} } });
        }

        /// 物理删除（就是 `.without(.soft_delete)`）：不改写成 UPDATE，已经软删除的行也删；
        /// 执行器上下文声明了 `hard_delete = .forbid` 时，没有软删除的实体要写它才能删
        pub fn hardDelete(self: Self) Delete(E, W, withWrite(o, .{ .filters = o.filters.off(.soft_delete), .hard = true })) {
            return self.rebuild(Delete(E, W, withWrite(o, .{ .filters = o.filters.off(.soft_delete), .hard = true })), .{});
        }

        /// 分批删除的顺序（接 limit）
        pub fn orderBy(self: Self, items: anytype) Delete(E, W, withWrite(o, .{ .order = @TypeOf(items) })) {
            return self.rebuild(Delete(E, W, withWrite(o, .{ .order = @TypeOf(items) })), .{ .o = items });
        }

        /// 只删前 n 行（按 orderBy）：循环到返回 0 就是分批删完
        pub fn limit(self: Self, n: u32) Delete(E, W, withWrite(o, .{ .limited = true })) {
            return self.rebuild(Delete(E, W, withWrite(o, .{ .limited = true })), .{ .lim = n });
        }

        /// 删到的行数不是 n 时 execute 返回 err
        pub fn expectRows(self: Self, n: u64, err: anyerror) Delete(E, W, withWrite(o, .{ .expect = true })) {
            return self.rebuild(Delete(E, W, withWrite(o, .{ .expect = true })), .{ .exp = ExpectRows{ .n = n, .err = err } });
        }

        /// 当前版本是 v 才删（删到 0 行是 error.VersionConflict）
        pub fn withVersion(self: Self, v: VersionArg(E)) Delete(E, W, withWrite(o, .{ .version = .given })) {
            return self.rebuild(Delete(E, W, withWrite(o, .{ .version = .given })), .{ .ver = v });
        }

        /// 关掉一个过滤条件（`.without(.tenant)`）
        pub fn without(self: Self, comptime f: orm.Filter) Delete(E, W, withWrite(o, .{ .filters = o.filters.off(f) })) {
            return self.rebuild(Delete(E, W, withWrite(o, .{ .filters = o.filters.off(f) })), .{});
        }

        /// 按主键删这一行；有乐观锁时带版本条件
        pub fn entity(_: Self, row: E) EntityWrite(E, .delete, o, .all) {
            return .{ .row = row };
        }

        /// 返回删掉的行的这几列
        pub fn returning(self: Self, comptime T: type) Returning(Self, T) {
            return .{ .q = self };
        }

        fn planFor(comptime returning_fields: []const []const u8) WritePlan {
            var lw: orm.Lower = .{};
            var spec: orm.WriteSpec = .{ .kind = .delete, .table = orm.tableOf(E), .filters = o.filters, .returning = returning_fields };
            writeConds(E, W, o, &lw, &spec);
            return .{ .spec = spec, .srcs = lw.srcs, .entity = E, .versioned = o.version == .given };
        }
        const plan = planFor(&.{});

        /// 执行器上下文声明了 `pub const hard_delete = .forbid;` 时：没有软删除的实体要显式 hardDelete()
        pub fn guard(comptime Db: type) void {
            const C = CtxOf(Db);
            if (@hasDecl(C, "hard_delete") and C.hard_delete == .forbid and orm.tableOf(E).soft_delete == null and !o.hard)
                @compileError("physical delete of " ++ orm.tableOf(E).name ++ " is forbidden (hard_delete = .forbid on the executor context); call hardDelete() to delete for real");
        }

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !planner.Statement {
            if (comptime @TypeOf(target) != @EnumLiteral() and @TypeOf(target) != planner.Dialect) guard(@TypeOf(target));
            return renderTo(plan, target, self, arena);
        }

        /// 删除，返回删掉的行数；条件全被跳过时是 error.UnconditionalWrite，不发语句
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            guard(@TypeOf(db));
            const n = try runExec(plan, self, db, arena, &.{});
            if (o.expect and n != self.exp.n) return self.exp.err;
            return n;
        }
    };
}

// ───────── 聚合保存 ─────────

/// 聚合保存（easy-query 的 save）：把一棵对象树写进库，全部在一个事务里（在事务里调用时是保存点）。
/// value 是要写的字段：列（只写给了的）和导航（对一是一个值或 null，对多是元组或切片）；带主键的是更新，不带的是插入。
/// include 列出要跟着存的导航（value 里有、include 里没有是编译错误），每项的选项：
/// - `.include = .{…}`：再往下一层；
/// - `.removed = .delete / .unlink / .keep`：库里有、列表里没有的子项怎么办（没写时：外键可空就置空，否则
///   error.RemovedChildrenNeedPolicy，不替你删；多对多默认只删中间表的行）；
/// - `.key = .title`：子项没带主键时按这一列在父项下找已有的行（有就更新）。
/// 多对一的目标先存、外键取它的列；子项的外键取父项（从库里读回的行）的列。返回读回的根行。
/// 任意条件、直达、oneOfMany 的关系不能保存（编译错误）。
pub fn save(comptime E: type, value: anytype, comptime include: anytype) Save(E, @TypeOf(value), include) {
    return .{ .value = value };
}

pub fn Save(comptime E: type, comptime V: type, comptime include: anytype) type {
    return struct {
        value: V,

        pub fn execute(self: @This(), db: anytype, arena: std.mem.Allocator) !E {
            var tx = try db.begin();
            defer tx.end();
            const row = try saveNode(E, V, include, self.value, &.{}, &.{}, null, txHandle(&tx), arena);
            try tx.commit();
            return row;
        }
    };
}

/// 按主键删一行和它拥有的子项（沿 include 里的对多导航，多对多删中间表的行），在一个事务里；
/// key 是主键的值（复合主键是带这几个字段的结构体）。有软删除的实体是软删除。返回这一行有没有删到
pub fn remove(comptime E: type, key: anytype, comptime include: anytype) Remove(E, @TypeOf(key), include) {
    return .{ .key = key };
}

pub fn Remove(comptime E: type, comptime K: type, comptime include: anytype) type {
    return struct {
        key: K,

        pub fn execute(self: @This(), db: anytype, arena: std.mem.Allocator) !bool {
            const pk = comptime keyOf(E);
            var key: [pk.len]orm.Value = undefined;
            inline for (pk, 0..) |f, i| {
                const v = if (pk.len == 1) self.key else @field(self.key, f);
                comptime orm.checkOperand(@FieldType(E, f), Norm(@TypeOf(v)), @typeName(E) ++ "." ++ f);
                key[i] = try orm.types.encode(arena, v);
            }
            var tx = try db.begin();
            defer tx.end();
            const n = try removeNode(E, include, &key, txHandle(&tx), arena);
            try tx.commit();
            return n > 0;
        }
    };
}

/// begin() 得到的事务当执行器用：事务是值时取地址，是指针（假执行器）时就是它
fn txHandle(tx: anytype) if (@typeInfo(@TypeOf(tx.*)) == .pointer) @TypeOf(tx.*) else @TypeOf(tx) {
    return if (comptime @typeInfo(@TypeOf(tx.*)) == .pointer) tx.* else tx;
}

/// 一层要存什么：列、多对一、对多的导航（不对的写法编译期报错）
const SaveShape = struct { columns: []const []const u8, to_one: []const []const u8, to_many: []const []const u8 };

fn saveShape(comptime E: type, comptime V: type, comptime inc: anytype) SaveShape {
    var out: SaveShape = .{ .columns = &.{}, .to_one = &.{}, .to_many = &.{} };
    for (@typeInfo(V).@"struct".field_names) |f| {
        if (orm.isEmbedded(E, f)) {
            // 值对象：给了的那几列
            var tmp: orm.Lower = .{};
            for (embedAssigns(@FieldType(E, f), @FieldType(V, f), f, &.{}, @typeName(E) ++ "." ++ f, &tmp)) |a| out.columns = out.columns ++ &[_][]const u8{a.field};
            continue;
        }
        if (@hasField(E, f)) {
            out.columns = out.columns ++ &[_][]const u8{f};
            continue;
        }
        const rel = orm.relationOf(E, f) orelse @compileError(@typeName(E) ++ " has no column or navigation '" ++ f ++ "' (in the value given to save)");
        if (!@hasField(@TypeOf(inc), f)) @compileError(@typeName(E) ++ "." ++ f ++ " is a navigation; list it in include to save it");
        if (rel.on != null or rel.path.len > 0 or rel.pick != null) @compileError(@typeName(E) ++ "." ++ f ++ " is a path / on / oneOfMany relation; it cannot be saved");
        if (rel.kind == .one) out.to_one = out.to_one ++ &[_][]const u8{f} else out.to_many = out.to_many ++ &[_][]const u8{f};
    }
    for (@typeInfo(@TypeOf(inc)).@"struct".field_names) |f| if (orm.relationOf(E, f) == null) @compileError("save include: " ++ @typeName(E) ++ " has no navigation '" ++ f ++ "'");
    return out;
}

fn subInclude(comptime opt: anytype) @TypeOf(if (@hasField(@TypeOf(opt), "include")) opt.include else .{}) {
    return if (@hasField(@TypeOf(opt), "include")) opt.include else .{};
}

fn contains2(comptime list: []const []const u8, comptime s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// 存一层：多对一的目标先存，再写这一行（fixed 是父项定下的外键列、matched 是按业务键找到的已有行的主键），
/// 读回来，再存对多的子项
fn saveNode(
    comptime E: type,
    comptime V: type,
    comptime inc: anytype,
    value: V,
    comptime fixed_fields: []const []const u8,
    fixed: []const orm.Value,
    matched: ?[]const orm.Value,
    db: anytype,
    arena: std.mem.Allocator,
) !E {
    const shape = comptime saveShape(E, V, inc);
    const pk = comptime keyOf(E);
    // 多对一导航定下的外键列
    const fk_fields = comptime blk: {
        var out: []const []const u8 = &.{};
        for (shape.to_one) |rn| out = out ++ orm.relationOf(E, rn).?.from;
        break :blk out;
    };
    var fk: [fk_fields.len]orm.Value = undefined;
    comptime var at = 0;
    inline for (shape.to_one) |rn| {
        const rel = comptime orm.relationOf(E, rn).?;
        const sub = @field(value, rn);
        const S = @TypeOf(sub);
        if (S == @TypeOf(null)) {
            inline for (rel.from, 0..) |_, i| fk[at + i] = .null;
        } else if (@typeInfo(S) == .optional) {
            if (sub) |x| {
                const target = try saveNode(rel.Target, @TypeOf(x), subInclude(@field(inc, rn)), x, &.{}, &.{}, null, db, arena);
                inline for (rel.to, 0..) |t, i| fk[at + i] = try orm.types.encode(arena, @field(target, t));
            } else inline for (rel.from, 0..) |_, i| {
                fk[at + i] = .null;
            }
        } else {
            const target = try saveNode(rel.Target, S, subInclude(@field(inc, rn)), sub, &.{}, &.{}, null, db, arena);
            inline for (rel.to, 0..) |t, i| fk[at + i] = try orm.types.encode(arena, @field(target, t));
        }
        at += rel.from.len;
    }

    // 这一行写的列：给了的列（主键、被外键覆盖的除外）+ 多对一的外键 + 父项定下的外键
    const own = comptime blk: {
        var out: []const []const u8 = &.{};
        for (shape.columns) |c| if (!orm.isKey(E, c) and !contains2(fk_fields, c) and !contains2(fixed_fields, c)) {
            out = out ++ &[_][]const u8{c};
        };
        break :blk out;
    };
    const set_fields = comptime own ++ fk_fields ++ fixed_fields;
    var vals: [set_fields.len]orm.Value = undefined;
    inline for (own, 0..) |c, i| {
        // 值对象里给 null 的列是 NULL（embedAssigns 已经查过可空）
        if (comptime !hasPath(V, c)) {
            vals[i] = .null;
        } else {
            comptime orm.checkOperand(orm.ColumnType(E, c), Norm(orm.FieldAt(V, c)), @typeName(E) ++ "." ++ c);
            vals[i] = try orm.types.encode(arena, orm.fieldAt(value, c));
        }
    }
    @memcpy(vals[own.len..][0..fk_fields.len], &fk);
    @memcpy(vals[own.len + fk_fields.len ..], fixed);

    // 带主键（或按业务键找到了已有的行）是更新，否则插入
    const has_pk = comptime blk: {
        for (pk) |f| if (!@hasField(V, f)) break :blk false;
        break :blk true;
    };
    var key: [pk.len]orm.Value = undefined;
    if (has_pk or matched != null) {
        if (matched) |m| {
            @memcpy(&key, m);
        } else if (comptime has_pk) {
            inline for (pk, 0..) |f, i| key[i] = try orm.types.encode(arena, @field(value, f));
        } else unreachable;
        if (set_fields.len > 0) {
            const n = try fixedExec(E, comptime updateByKey(E, set_fields), try concat(arena, orm.Value, &vals, &key), db, arena, &key);
            if (n == 0) return error.RowNotFound;
        }
    } else {
        const rows = try fixedQuery(E, comptime insertReturningKey(E, set_fields), &vals, db, arena);
        if (rows.len == 0) return error.NotInserted;
        @memcpy(&key, rows[0][0..pk.len]);
    }
    const row = (try selectByKey(E, &key, db, arena)) orelse return error.RowNotFound;
    inline for (shape.to_many) |rn| try saveChildren(E, rn, @field(inc, rn), row, @field(value, rn), db, arena);
    return row;
}

/// 存一个对多导航下的子项，再按 removed 处理库里有、列表里没有的
fn saveChildren(comptime E: type, comptime rn: []const u8, comptime opt: anytype, parent: E, items: anytype, db: anytype, arena: std.mem.Allocator) !void {
    const rel = comptime orm.relationOf(E, rn).?;
    const C = rel.Target;
    if (rel.Through != void) return saveLinks(E, rn, opt, parent, items, db, arena);
    const child_pk = comptime keyOf(C);
    var pvals: [rel.from.len]orm.Value = undefined;
    inline for (rel.from, 0..) |f, i| pvals[i] = try orm.types.encode(arena, @field(parent, f));
    var kept: std.ArrayList([]const orm.Value) = .empty;
    const T = @TypeOf(items);
    if (@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".is_tuple) {
        inline for (@typeInfo(T).@"struct".field_names) |i| try kept.append(arena, try saveChild(E, rn, opt, &pvals, @field(items, i), db, arena));
    } else {
        for (items) |item| try kept.append(arena, try saveChild(E, rn, opt, &pvals, item, db, arena));
    }
    // 库里这个父项下有、这次没给的
    const existing = try fixedQuery(C, comptime selectKeysWhere(C, rel.to), &pvals, db, arena);
    var removed: std.ArrayList([]const orm.Value) = .empty;
    for (existing) |row| {
        const k = row[0..child_pk.len];
        const still = for (kept.items) |x| {
            if (sameValues(x, k)) break true;
        } else false;
        if (!still) try removed.append(arena, k);
    }
    if (removed.items.len == 0) return;
    const nullable = comptime blk: {
        for (rel.to) |f| if (@typeInfo(@FieldType(C, f)) != .optional) break :blk false;
        break :blk true;
    };
    const policy: enum { delete, unlink, keep, refuse } = comptime if (!@hasField(@TypeOf(opt), "removed")) (if (nullable) .unlink else .refuse) else if (opt.removed == .delete) .delete else if (opt.removed == .unlink) .unlink else if (opt.removed == .keep) .keep else @compileError("save include: removed must be .delete, .unlink or .keep");
    switch (policy) {
        .delete => for (removed.items) |k| {
            _ = try removeNode(C, subInclude(opt), k, db, arena);
        },
        .unlink => {
            if (!nullable) @compileError(@typeName(C) ++ ": removed = .unlink needs a nullable foreign key; use .delete or .keep");
            for (removed.items) |k| {
                var nulls: [rel.to.len]orm.Value = @splat(.null);
                _ = try fixedExec(C, comptime updateByKey(C, rel.to), try concat(arena, orm.Value, &nulls, k), db, arena, k);
            }
        },
        .keep => {},
        // 外键不可空又没说怎么办：不替调用方删（原版报 "cannot be null; set removed"）
        .refuse => return error.RemovedChildrenNeedPolicy,
    }
}

/// 存一个子项，返回它的主键；没带主键但给了业务键（`.key`）时先在父项下按它找已有的行
fn saveChild(comptime E: type, comptime rn: []const u8, comptime opt: anytype, pvals: []const orm.Value, item: anytype, db: anytype, arena: std.mem.Allocator) ![]const orm.Value {
    const rel = comptime orm.relationOf(E, rn).?;
    const C = rel.Target;
    const I = @TypeOf(item);
    const child_pk = comptime keyOf(C);
    var matched: ?[]const orm.Value = null;
    if (comptime @hasField(@TypeOf(opt), "key") and !@hasField(I, child_pk[0])) {
        const kf = comptime @tagName(opt.key);
        if (comptime !@hasField(I, kf)) @compileError(@typeName(C) ++ ": the child has neither its primary key nor the business key '" ++ kf ++ "'");
        const args = try concat(arena, orm.Value, pvals, &.{try orm.types.encode(arena, @field(item, kf))});
        const found = try fixedQuery(C, comptime selectKeysWhere(C, rel.to ++ &[_][]const u8{kf}), args, db, arena);
        if (found.len > 0) matched = found[0][0..child_pk.len];
    }
    const saved = try saveNode(C, I, subInclude(opt), item, rel.to, pvals, matched, db, arena);
    const key = try arena.alloc(orm.Value, child_pk.len);
    inline for (child_pk, 0..) |f, i| key[i] = try orm.types.encode(arena, @field(saved, f));
    return key;
}

/// 多对多：带主键的只连上（还给了别的列时先更新），不带的先插入目标；中间表补上缺的行，
/// 列表里没有的连接默认删掉（目标本身不动），`.removed = .keep` 时保留
fn saveLinks(comptime E: type, comptime rn: []const u8, comptime opt: anytype, parent: E, items: anytype, db: anytype, arena: std.mem.Allocator) !void {
    const rel = comptime orm.relationOf(E, rn).?;
    const J = rel.Through;
    const to_fields: []const []const u8 = comptime if (rel.to.len > 0) rel.to else keyOf(rel.Target);
    const from_fields: []const []const u8 = comptime if (rel.from.len > 0) rel.from else keyOf(E);
    var pvals: [from_fields.len]orm.Value = undefined;
    inline for (from_fields, 0..) |f, i| pvals[i] = try orm.types.encode(arena, @field(parent, f));
    var wanted: std.ArrayList([]const orm.Value) = .empty;
    const T = @TypeOf(items);
    if (@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".is_tuple) {
        inline for (@typeInfo(T).@"struct".field_names) |i| try wanted.append(arena, try linkTarget(rel.Target, to_fields, subInclude(opt), @field(items, i), db, arena));
    } else {
        for (items) |item| try wanted.append(arena, try linkTarget(rel.Target, to_fields, subInclude(opt), item, db, arena));
    }
    const existing = try fixedQuery(J, comptime selectFieldsWhere(J, rel.through_to, rel.through_from), &pvals, db, arena);
    for (wanted.items) |w| {
        const have = for (existing) |row| {
            if (sameValues(row[0..to_fields.len], w)) break true;
        } else false;
        if (!have) _ = try fixedExec(J, comptime insertFields(J, rel.through_from ++ rel.through_to), try concat(arena, orm.Value, &pvals, w), db, arena, &.{});
    }
    const keep = comptime @hasField(@TypeOf(opt), "removed") and opt.removed == .keep;
    if (!keep) for (existing) |row| {
        const k = row[0..to_fields.len];
        const still = for (wanted.items) |w| {
            if (sameValues(w, k)) break true;
        } else false;
        if (!still) _ = try fixedExec(J, comptime deleteWhereFields(J, rel.through_from ++ rel.through_to), try concat(arena, orm.Value, &pvals, k), db, arena, &.{});
    };
}

/// 多对多的一个目标：只带主键的直接用，否则存一下（插入或更新）；返回中间表里要连的那几列的值
fn linkTarget(comptime T: type, comptime to_fields: []const []const u8, comptime inc: anytype, item: anytype, db: anytype, arena: std.mem.Allocator) ![]const orm.Value {
    const I = @TypeOf(item);
    const only_key = comptime blk: {
        for (@typeInfo(I).@"struct".field_names) |f| if (!orm.isKey(T, f)) break :blk false;
        for (to_fields) |f| if (!@hasField(I, f)) break :blk false;
        break :blk true;
    };
    const out = try arena.alloc(orm.Value, to_fields.len);
    if (only_key) {
        inline for (to_fields, 0..) |f, i| out[i] = try orm.types.encode(arena, @field(item, f));
    } else {
        const saved = try saveNode(T, I, inc, item, &.{}, &.{}, null, db, arena);
        inline for (to_fields, 0..) |f, i| out[i] = try orm.types.encode(arena, @field(saved, f));
    }
    return out;
}

/// 删一行：先沿 include 删它拥有的子项（对多递归删、多对多删中间表的行），再删它
fn removeNode(comptime E: type, comptime inc: anytype, key: []const orm.Value, db: anytype, arena: std.mem.Allocator) !u64 {
    const names = comptime @typeInfo(@TypeOf(inc)).@"struct".field_names;
    if (names.len > 0) {
        const parent = (try selectByKey(E, key, db, arena)) orelse return 0;
        inline for (names) |rn| {
            const rel = comptime orm.relationOf(E, rn) orelse @compileError("remove include: " ++ @typeName(E) ++ " has no navigation '" ++ rn ++ "'");
            if (rel.kind != .many or rel.on != null or rel.path.len > 0) @compileError("remove include: '" ++ rn ++ "' must be a plain to-many navigation (the children the row owns)");
            const from_fields: []const []const u8 = comptime if (rel.from.len > 0) rel.from else keyOf(E);
            var pvals: [from_fields.len]orm.Value = undefined;
            inline for (from_fields, 0..) |f, i| pvals[i] = try orm.types.encode(arena, @field(parent, f));
            if (rel.Through != void) {
                _ = try fixedExec(rel.Through, comptime deleteWhereFields(rel.Through, rel.through_from), &pvals, db, arena, &.{});
            } else {
                const C = rel.Target;
                const child_pk = comptime keyOf(C);
                for (try fixedQuery(C, comptime selectKeysWhere(C, rel.to), &pvals, db, arena)) |row| {
                    _ = try removeNode(C, subInclude(@field(inc, rn)), row[0..child_pk.len], db, arena);
                }
            }
        }
    }
    return fixedExec(E, comptime deleteWhereFields(E, keyOf(E)), key, db, arena, key);
}

fn sameValues(a: []const orm.Value, b: []const orm.Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!valueEql(x, y)) return false;
    return true;
}

// 保存、删除用的几种语句：编译期造好，参数是按位置的 0..n-1（值在运行期拼成一个数组）

fn paramsFrom(comptime fields: []const []const u8, comptime first: u16) []const orm.WriteSpec.Assign {
    var out: []const orm.WriteSpec.Assign = &.{};
    for (fields, 0..) |f, i| out = out ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = .{ .param = first + i } }};
    return out;
}

fn eqParams(comptime fields: []const []const u8, comptime first: u16) []const orm.Expr {
    var out: []const orm.Expr = &.{};
    for (fields, 0..) |f, i| out = out ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", f), .{ .param = first + i })};
    return out;
}

fn updateByKey(comptime E: type, comptime set: []const []const u8) orm.WriteSpec {
    const pk = keyOf(E);
    return .{ .kind = .update, .table = orm.tableOf(E), .set = paramsFrom(set, 0), .where = eqParams(pk, set.len), .params = set.len + pk.len };
}

fn insertReturningKey(comptime E: type, comptime set: []const []const u8) orm.WriteSpec {
    return .{ .kind = .insert, .table = orm.tableOf(E), .set = paramsFrom(set, 0), .returning = keyOf(E), .params = set.len };
}

fn insertFields(comptime E: type, comptime set: []const []const u8) orm.WriteSpec {
    return .{ .kind = .insert, .table = orm.tableOf(E), .set = paramsFrom(set, 0), .params = set.len };
}

fn deleteWhereFields(comptime E: type, comptime fields: []const []const u8) orm.WriteSpec {
    return .{ .kind = .delete, .table = orm.tableOf(E), .where = eqParams(fields, 0), .params = fields.len };
}

fn selectFieldsWhere(comptime E: type, comptime cols: []const []const u8, comptime fields: []const []const u8) orm.SelectSpec {
    var columns: []const orm.Column = &.{};
    for (cols) |c| columns = columns ++ &[_]orm.Column{.{ .e = orm.col("", "", c), .as = c }};
    return .{ .table = orm.tableOf(E), .columns = columns, .where = eqParams(fields, 0), .params = fields.len };
}

fn selectKeysWhere(comptime E: type, comptime fields: []const []const u8) orm.SelectSpec {
    return selectFieldsWhere(E, keyOf(E), fields);
}

/// 按主键读一行（过滤条件照加）
fn selectByKey(comptime E: type, key: []const orm.Value, db: anytype, arena: std.mem.Allocator) !?E {
    const spec: orm.SelectSpec = comptime .{ .table = orm.tableOf(E), .where = eqParams(keyOf(E), 0), .params = keyOf(E).len };
    const rows = try fixedQuery(E, spec, key, db, arena);
    if (rows.len == 0) return null;
    return try decode(E, comptime orm.columnFields(E), "", &.{}, rows[0], arena);
}

/// 按执行器规划（编译期）、渲染：vals 是前端的参数，接上规划器要的上下文 / 规则的值
fn fixedStatement(comptime E: type, comptime spec: anytype, vals: []const orm.Value, db: anytype, arena: std.mem.Allocator) !planner.Statement {
    const env = comptime envOf(@TypeOf(db));
    const t = comptime blk: {
        var s = spec;
        s.filters = s.filters.both(env.filters);
        break :blk if (@TypeOf(spec) == orm.SelectSpec) planner.compile(s, env.d) else planner.compileWrite(s, env.d);
    };
    const extra = try ctxValues(arena, t.ctx, E, ctxOf(db));
    return planner.render(arena, t, try concat(arena, orm.Value, vals, &extra));
}

fn fixedQuery(comptime E: type, comptime spec: anytype, vals: []const orm.Value, db: anytype, arena: std.mem.Allocator) ![]const []const orm.Value {
    if (comptime @TypeOf(spec) == orm.WriteSpec) comptime noWrites(@TypeOf(db));
    const st = try fixedStatement(E, spec, vals, db, arena);
    const rows = try db.query(arena, st.sql, st.params);
    if (@TypeOf(spec) == orm.WriteSpec) {
        const plan: WritePlan = comptime .{ .spec = spec, .srcs = &.{}, .entity = E };
        try afterWrite(plan, db, arena, st, rows.len, if (rows.len > 0) rows[0] else &.{}, comptime setNames(spec), &.{});
    }
    return rows;
}

fn fixedExec(comptime E: type, comptime spec: orm.WriteSpec, vals: []const orm.Value, db: anytype, arena: std.mem.Allocator, key: []const orm.Value) !u64 {
    comptime noWrites(@TypeOf(db));
    const st = try fixedStatement(E, spec, vals, db, arena);
    const n = try db.exec(arena, st.sql, st.params);
    const plan: WritePlan = comptime .{ .spec = spec, .srcs = &.{}, .entity = E };
    try afterWrite(plan, db, arena, st, n, key, comptime setNames(spec), &.{});
    return n;
}

// ───────── 测试 ─────────

const schema = @import("schema.zig");
const User = schema.User;
const testing = @import("testing.zig");
const expectSql = testing.expectSql;
const refs = @import("refs.zig");

test "链式：多对一是 LEFT JOIN、一对多是 EXISTS，导航层数不限" {
    const u = refs.user;
    const p = u.posts().it;
    const q = from(User).where(.{
        u.company().city.eq("Hangzhou"),
        u.company().name.startsWith("Acme"),
        u.posts().any(.{ p.score.gt(10), p.comments().any(.{p.comments().it.body.like("%orm%")}) }),
        or_(.{ u.age.isNull(), .{ u.age.lt(18), u.company_id.isNotNull() } }),
    });
    try expectSql(q, "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE t1.city = $1 AND t1.name LIKE $2" ++
        " AND EXISTS (SELECT 1 FROM t_post t2 WHERE t2.user_id = t0.id AND t2.score > $3" ++
        " AND EXISTS (SELECT 1 FROM t_comment t3 WHERE t3.post_id = t2.id AND t3.content LIKE $4))" ++
        " AND (t0.age IS NULL OR (t0.age < $5 AND t0.company_id IS NOT NULL))", &.{
        .{ .text = "Hangzhou" }, .{ .text = "Acme%" }, .{ .int = 10 }, .{ .text = "%orm%" }, .{ .int = 18 },
    });
    // 不限层数：第四层照样能点
    const deep = from(schema.Comment).where(.{refs.comment.post().user().company().city.eq("Hangzhou")});
    try expectSql(deep, "SELECT t0.id, t0.post_id, t0.content FROM t_comment t0 LEFT JOIN t_post t1 ON t1.id = t0.post_id" ++
        " LEFT JOIN t_user t2 ON t2.id = t1.user_id LEFT JOIN t_company t3 ON t3.id = t2.company_id WHERE t3.city = $1", &.{.{ .text = "Hangzhou" }});
}

test "链式：if … else null 的条件在运行期决定留不留，多次 where 叠加、排序、分页" {
    const u = refs.user;
    const Form = struct { name: ?[]const u8 = null, min_age: ?i32 = null };
    const head = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0";
    const cases = [_]struct { Form, []const u8, []const orm.Value }{
        .{ .{ .min_age = 30 }, head ++ " WHERE t0.age >= $1 AND t0.company_id IS NOT NULL ORDER BY t0.created_at DESC, t0.id LIMIT $2", &.{ .{ .int = 30 }, .{ .int = 20 } } },
        .{ .{ .name = "li" }, head ++ " WHERE t0.name LIKE $1 AND t0.company_id IS NOT NULL ORDER BY t0.created_at DESC, t0.id LIMIT $2", &.{ .{ .text = "li" }, .{ .int = 20 } } },
        .{ .{}, head ++ " WHERE t0.company_id IS NOT NULL ORDER BY t0.created_at DESC, t0.id LIMIT $1", &.{.{ .int = 20 }} },
    };
    for (cases) |c| {
        const form, const expected, const params = c;
        const q = from(User)
            .where(.{
                if (form.name) |s| u.name.like(s) else null,
                if (form.min_age) |a| u.age.ge(a) else null,
            })
            .where(.{u.company_id.isNotNull()})
            .orderBy(.{ u.created_at.desc(), u.id })
            .limit(20);
        try expectSql(q, expected, params);
    }
}

const CommentCard = struct { body: []const u8 };
const PostCard = struct { title: []const u8, author: []const u8, comments: []const CommentCard };
const UserCard = struct { id: i64, company: ?[]const u8, post_count: u32, posts: []const PostCard };

test "链式：select(结果类型, 映射)，同名列自动取，toList 用第二条查询拼成两层对象树" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 代码生成的引用 + 声明的结果类型：两边 ZLS 都能补全
    const u = refs.user;
    const p = u.posts().it;
    const q = from(User)
        .where(.{u.age.ge(18)})
        .orderBy(.{u.id})
        .select(UserCard, .{
            .company = u.company().name, // id 不写：取 User 同名的列
            .post_count = u.posts().count(),
            .posts = u.posts().where(.{p.score.gt(0)}).orderBy(.{p.score.desc()}).toList(.{
                .author = p.user().name, // title 取 Post 同名的列
                .comments = p.comments().toList(.{}), // body 取 Comment 同名的列（库里叫 content）
            }),
        });
    try std.testing.expectEqual(UserCard, @TypeOf(q).Row);

    var db: testing.FakeDb = .{ .responses = &.{
        // 用户：id, company, post_count, __k_posts
        &.{
            &.{ .{ .int = 1 }, .{ .text = "Acme" }, .{ .int = 2 }, .{ .int = 1 } },
            &.{ .{ .int = 2 }, .null, .{ .int = 0 }, .{ .int = 2 } },
        },
        // 帖子：title, author, __k_comments, __parent
        &.{
            &.{ .{ .text = "orm in zig" }, .{ .text = "ann" }, .{ .int = 10 }, .{ .int = 1 } },
            &.{ .{ .text = "comptime" }, .{ .text = "ann" }, .{ .int = 11 }, .{ .int = 1 } },
        },
        // 评论：body, __parent
        &.{
            &.{ .{ .text = "nice" }, .{ .int = 10 } },
            &.{ .{ .text = "+1" }, .{ .int = 10 } },
        },
    } };
    const users: []UserCard = try q.toList(&db, arena);

    try std.testing.expectEqualStrings("SELECT t0.id AS id, t1.name AS company," ++
        " (SELECT COUNT(*) FROM t_post t2 WHERE t2.user_id = t0.id) AS post_count, t0.id AS __k_posts" ++
        " FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id WHERE t0.age >= $1 ORDER BY t0.id", db.sqls[0]);
    try std.testing.expectEqualStrings("SELECT t0.title AS title, t1.name AS author, t0.id AS __k_comments, t0.user_id AS __parent" ++
        " FROM t_post t0 LEFT JOIN t_user t1 ON t1.id = t0.user_id WHERE t0.user_id = ANY($1) AND t0.score > $2 ORDER BY t0.score DESC", db.sqls[1]);
    try std.testing.expectEqualStrings("SELECT t0.content AS body, t0.post_id AS __parent FROM t_comment t0 WHERE t0.post_id = ANY($1)", db.sqls[2]);
    try std.testing.expectEqual(2, users.len);
    try std.testing.expectEqualStrings("Acme", users[0].company.?);
    try std.testing.expectEqual(null, users[1].company);
    try std.testing.expectEqual(2, users[0].posts.len);
    try std.testing.expectEqualStrings("+1", users[0].posts[0].comments[1].body);
    try std.testing.expectEqual(0, users[0].posts[1].comments.len);
}

const PostStat = struct { user_id: i64, posts: i64, best: ?i32, avg_score: ?f64 };

test "链式：groupBy / having / 聚合，结果是声明的类型" {
    const p = refs.post;
    const q = from(schema.Post)
        .where(.{p.score.gt(0)})
        .groupBy(.{p.user_id})
        .having(.{count().ge(2)})
        .select(PostStat, .{ .posts = count(), .best = p.score.max(), .avg_score = p.score.avg() }) // user_id 取同名的列
        .orderBy(.{p.score.max().desc()});
    try expectSql(q, "SELECT t0.user_id AS user_id, COUNT(*) AS posts, MAX(t0.score) AS best, AVG(t0.score) AS avg_score" ++
        " FROM t_post t0 WHERE t0.score > $1 GROUP BY t0.user_id HAVING COUNT(*) >= $2 ORDER BY MAX(t0.score) DESC", &.{ .{ .int = 0 }, .{ .int = 2 } });
}

test "链式：一对多上的聚合子查询（max / sum，导航上的 where 进子查询）" {
    const u = refs.user;
    const p = u.posts().it;
    const q = from(User).select(struct { id: i64, best: ?i32, total: ?i64 }, .{
        .best = u.posts().max(p.score),
        .total = u.posts().where(.{p.score.gt(0)}).sum(p.score),
    });
    try expectSql(q, "SELECT t0.id AS id, (SELECT MAX(t1.score) FROM t_post t1 WHERE t1.user_id = t0.id) AS best," ++
        " (SELECT SUM(t2.score) FROM t_post t2 WHERE t2.user_id = t0.id AND t2.score > $1) AS total FROM t_user t0", &.{.{ .int = 0 }});
}

test "链式：first / count / exists / toPage" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const u = refs.user;
    const base = from(User).where(.{u.age.ge(18)}).orderBy(.{u.id});
    var db: testing.FakeDb = .{ .responses = &.{
        &.{&.{.{ .int = 42 }}}, // count
        &.{&.{.{ .int = 1 }}}, // exists
        &.{&.{ .{ .int = 7 }, .{ .text = "ann" }, .null, .null, .{ .int = 0 } }}, // first
        &.{&.{.{ .int = 42 }}}, // toPage 的 count
        &.{}, // toPage 的那一页
    } };
    try std.testing.expectEqual(42, try base.count(&db, arena));
    try std.testing.expect(try base.exists(&db, arena));
    const one = (try base.first(&db, arena)).?;
    try std.testing.expectEqualStrings("ann", one.name);
    const page = try base.toPage(&db, arena, 3, 10);
    try std.testing.expectEqual(42, page.total);
    try std.testing.expectEqual(0, page.rows.len);

    const select_all = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0 WHERE t0.age >= $1 ORDER BY t0.id";
    try std.testing.expectEqualStrings("SELECT COUNT(*) AS v FROM t_user t0 WHERE t0.age >= $1", db.sqls[0]);
    try std.testing.expectEqualStrings("SELECT 1 AS v FROM t_user t0 WHERE t0.age >= $1 LIMIT 1", db.sqls[1]);
    try std.testing.expectEqualStrings(select_all ++ " LIMIT $2", db.sqls[2]);
    try std.testing.expectEqualDeep(&[_]orm.Value{ .{ .int = 18 }, .{ .int = 1 } }, db.params[2]);
    try std.testing.expectEqualStrings(select_all ++ " LIMIT $2 OFFSET $3", db.sqls[4]);
    try std.testing.expectEqualDeep(&[_]orm.Value{ .{ .int = 18 }, .{ .int = 10 }, .{ .int = 20 } }, db.params[4]);
}

const CompanyCard = struct { name: []const u8, city: ?[]const u8 };
const UserWithCompany = struct { id: i64, company: ?CompanyCard };

test "链式：结果里的嵌套对象按多对一取，外键可空时对象可空，也可以给子映射" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const u = refs.user;

    const q = from(User).select(UserWithCompany, .{});
    try expectSql(q, "SELECT t0.id AS id, t1.id AS __n_company, t1.name AS company__name, t1.city AS company__city" ++
        " FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id", &.{});
    var db: testing.FakeDb = .{ .responses = &.{&.{
        &.{ .{ .int = 1 }, .{ .int = 5 }, .{ .text = "Acme" }, .null },
        &.{ .{ .int = 2 }, .null, .null, .null },
    }} };
    const rows: []UserWithCompany = try q.toList(&db, arena);
    try std.testing.expectEqualStrings("Acme", rows[0].company.?.name);
    try std.testing.expectEqual(null, rows[0].company.?.city);
    try std.testing.expectEqual(null, rows[1].company);

    // 外键不可空（Post.user_id）：对象可以是非可空的，也不取 __n_ 列
    try expectSql(from(schema.Post).select(struct { title: []const u8, user: struct { name: []const u8 } }, .{}),
        "SELECT t0.title AS title, t1.name AS user__name FROM t_post t0 LEFT JOIN t_user t1 ON t1.id = t0.user_id", &.{});
    // 子映射：嵌套对象里的字段也可以不同名
    try expectSql(from(User).select(struct { id: i64, company: ?struct { label: ?[]const u8 } }, .{ .company = .{ .label = u.company().city } }),
        "SELECT t0.id AS id, t1.id AS __n_company, t1.city AS company__label FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id", &.{});
}

test "链式：软删除的条件加在根表、JOIN 的 ON、子查询和 toList 的第二条查询，without(.soft_delete) 全都关掉" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = refs.article;
    const r = a.replies().it;

    const q = from(schema.Article).where(.{a.replies().any(.{r.body.eq("x")})});
    try expectSql(q, "SELECT t0.id, t0.title, t0.author_id, t0.deleted_at FROM t_article t0" ++
        " WHERE EXISTS (SELECT 1 FROM t_reply t1 WHERE t1.article_id = t0.id AND t1.deleted_at IS NULL AND t1.body = $1)" ++
        " AND t0.deleted_at IS NULL", &.{.{ .text = "x" }});
    try expectSql(q.without(.soft_delete), "SELECT t0.id, t0.title, t0.author_id, t0.deleted_at FROM t_article t0" ++
        " WHERE EXISTS (SELECT 1 FROM t_reply t1 WHERE t1.article_id = t0.id AND t1.body = $1)", &.{.{ .text = "x" }});
    // JOIN：条件在 ON 里，关联不上的主表行不会被 WHERE 滤掉
    try expectSql(from(schema.Reply).where(.{refs.reply.article().title.eq("t")}), "SELECT t0.id, t0.article_id, t0.body, t0.deleted_at FROM t_reply t0" ++
        " LEFT JOIN t_article t1 ON t1.id = t0.article_id AND t1.deleted_at IS NULL WHERE t1.title = $1 AND t0.deleted_at IS NULL", &.{.{ .text = "t" }});
    // toList 的第二条查询也加
    var db: testing.FakeDb = .{ .responses = &.{ &.{&.{ .{ .int = 1 }, .{ .int = 1 } }}, &.{} } };
    _ = try from(schema.Article).select(struct { id: i64, replies: []const struct { body: []const u8 } }, .{ .replies = a.replies().toList(.{}) }).toList(&db, arena);
    try std.testing.expectEqualStrings("SELECT t0.body AS body, t0.article_id AS __parent FROM t_reply t0 WHERE t0.article_id = ANY($1) AND t0.deleted_at IS NULL", db.sqls[1]);
}

test "内存里算的字段：结果类型上的方法、有默认值的字段不进 SQL" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const Card = struct {
        name: []const u8,
        age: ?i32,
        /// 映射没给、表里也没有：取默认值，查完在内存里填
        badge: []const u8 = "",
        pub fn adult(c: @This()) bool {
            return (c.age orelse 0) >= 18;
        }
    };
    var db: testing.FakeDb = .{ .responses = &.{&.{&.{ .{ .text = "ann" }, .{ .int = 20 } }}} };
    const rows = try from(User).select(Card, .{}).toList(&db, arena_state.allocator());
    try std.testing.expectEqualStrings("SELECT t0.name AS name, t0.age AS age FROM t_user t0", db.sqls[0]);
    try std.testing.expect(rows[0].adult());
    try std.testing.expectEqualStrings("", rows[0].badge);
}

test "链式：按列类型的函数（文本 / 数字）、BETWEEN、NOT IN、LIKE 家族" {
    const u = refs.user;
    try expectSql(from(User).where(.{
        u.name.lower().eq("ann"),
        u.name.contains("an"),
        u.name.endsWith("n"),
        u.name.trim().length().gt(2),
        u.age.between(18, 30),
        u.id.notIn(.{ 1, 2 }),
        u.age.times(2).minus(1).abs().lt(100),
    }), "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0 WHERE LOWER(t0.name) = $1" ++
        " AND t0.name LIKE $2 AND t0.name LIKE $3 AND LENGTH(TRIM(t0.name)) > $4 AND t0.age BETWEEN $5 AND $6" ++
        " AND t0.id NOT IN ($7, $8) AND ABS(((t0.age * $9) - $10)) < $11", &.{
        .{ .text = "ann" }, .{ .text = "%an%" }, .{ .text = "%n" }, .{ .int = 2 }, .{ .int = 18 }, .{ .int = 30 }, .{ .int = 1 }, .{ .int = 2 }, .{ .int = 2 }, .{ .int = 1 }, .{ .int = 100 },
    });
    // 函数的结果也能放进 select：LENGTH 是 i32，源列可空时结果可空
    try expectSql(from(schema.Company).select(struct { name: []const u8, city_len: ?i32 }, .{ .name = refs.company.name.upper(), .city_len = refs.company.city.length() }),
        "SELECT UPPER(t0.name) AS name, LENGTH(t0.city) AS city_len FROM t_company t0", &.{});
}

test "链式：窗口函数（排名、聚合 over），在 select 和 orderBy 里" {
    const p = refs.post;
    const q = from(schema.Post).select(struct { title: []const u8, rn: i64, user_total: ?i64 }, .{
        .rn = rowNumber().over(.{p.user_id}, .{p.score.desc()}),
        .user_total = p.score.sum().over(.{p.user_id}, .{}),
    }).orderBy(.{rank().over(.{}, .{p.score.desc()})});
    try expectSql(q, "SELECT t0.title AS title, ROW_NUMBER() OVER (PARTITION BY t0.user_id ORDER BY t0.score DESC) AS rn," ++
        " SUM(t0.score) OVER (PARTITION BY t0.user_id) AS user_total FROM t_post t0 ORDER BY RANK() OVER (ORDER BY t0.score DESC)", &.{});
}

test "链式：显式 join（inner / left），join 进来的表也能导航，软删除放进 ON" {
    const u = refs.user;
    const p = refs.post.as("p");
    try expectSql(from(User)
        .innerJoin(p, .{p.user_id.eq(u.id)})
        .where(.{p.score.gt(10)})
        .select(struct { name: []const u8, title: []const u8 }, .{ .title = p.title }), "SELECT t0.name AS name, t1.title AS title FROM t_user t0" ++
        " INNER JOIN t_post t1 ON t1.user_id = t0.id WHERE t1.score > $1", &.{.{ .int = 10 }});

    // LEFT JOIN：用到它的列的字段要可空；根表的隐式 join 在前、join 进来的表自己的隐式 join 紧跟它的 ON
    const a = refs.article.as("a");
    const q = from(User)
        .leftJoin(a, .{a.author_id.eq(u.id)})
        .where(.{ a.author().name.ne("x"), u.company().city.eq("Hangzhou") })
        .select(struct { id: i64, title: ?[]const u8, title_len: ?i64 }, .{ .title = a.title, .title_len = a.id.plus(1) });
    try expectSql(q, "SELECT t0.id AS id, t1.title AS title, (t1.id + $1) AS title_len FROM t_user t0 LEFT JOIN t_company t3 ON t3.id = t0.company_id" ++
        " LEFT JOIN t_article t1 ON t1.author_id = t0.id AND t1.deleted_at IS NULL LEFT JOIN t_user t2 ON t2.id = t1.author_id" ++
        " WHERE t2.name <> $2 AND t3.city = $3", &.{ .{ .int = 1 }, .{ .text = "x" }, .{ .text = "Hangzhou" } });
}

test "链式：多对多和一对多写法一样，子查询和 toList 的第二条查询都 JOIN 中间表" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const u = refs.user;
    const r = u.roles().it;
    try expectSql(from(User).where(.{u.roles().any(.{r.name.eq("admin")})}), "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " WHERE EXISTS (SELECT 1 FROM t_role t1 INNER JOIN t_user_role t2 ON t2.role_id = t1.id WHERE t2.user_id = t0.id AND t1.name = $1)", &.{.{ .text = "admin" }});

    const Row = struct { id: i64, n: u32, roles: []const struct { name: []const u8 } };
    const q = from(User).select(Row, .{ .n = u.roles().count(), .roles = u.roles().orderBy(.{r.name}).toList(.{}) });
    var db: testing.FakeDb = .{ .responses = &.{
        &.{ &.{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 1 } }, &.{ .{ .int = 2 }, .{ .int = 0 }, .{ .int = 2 } } },
        &.{ &.{ .{ .text = "admin" }, .{ .int = 1 } }, &.{ .{ .text = "dev" }, .{ .int = 1 } } },
    } };
    const rows = try q.toList(&db, arena);
    try std.testing.expectEqualStrings("SELECT t0.id AS id, (SELECT COUNT(*) FROM t_role t1 INNER JOIN t_user_role t2 ON t2.role_id = t1.id WHERE t2.user_id = t0.id) AS n," ++
        " t0.id AS __k_roles FROM t_user t0", db.sqls[0]);
    try std.testing.expectEqualStrings("SELECT t0.name AS name, t1.user_id AS __parent FROM t_role t0 INNER JOIN t_user_role t1 ON t1.role_id = t0.id" ++
        " WHERE t1.user_id = ANY($1) ORDER BY t0.name", db.sqls[1]);
    try std.testing.expectEqual(2, rows[0].roles.len);
    try std.testing.expectEqualStrings("dev", rows[0].roles[1].name);
    try std.testing.expectEqual(0, rows[1].roles.len);
}

test "链式：主键——find、按主键整行更新 / 删除、传整个实体的 insert 不写自增列、多行 insert、复合主键" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ann: User = .{ .id = 7, .name = "ann", .age = 30, .company_id = null, .created_at = 1 };
    try expectSql(update(User).entity(ann), "UPDATE t_user AS t0 SET name = $1, age = $2, company_id = $3, created_at = $4 WHERE t0.id = $5", &.{
        .{ .text = "ann" }, .{ .int = 30 }, .null, .{ .int = 1 }, .{ .int = 7 },
    });
    try expectSql(delete(User).entity(ann), "DELETE FROM t_user AS t0 WHERE t0.id = $1", &.{.{ .int = 7 }});
    try expectSql(insert(User).values(ann), "INSERT INTO t_user (name, age, company_id, created_at) VALUES ($1, $2, $3, $4) RETURNING id", &.{
        .{ .text = "ann" }, .{ .int = 30 }, .null, .{ .int = 1 },
    });
    const companies = [_]schema.Company{ .{ .id = 0, .name = "a", .city = null }, .{ .id = 0, .name = "b", .city = "x" } };
    try expectSql(insert(schema.Company).values(&companies), "INSERT INTO t_company (name, city) VALUES ($1, $2), ($3, $4) RETURNING id", &.{
        .{ .text = "a" }, .null, .{ .text = "b" }, .{ .text = "x" },
    });
    // 多行 + upsert：冲突子句在所有行后面
    const c = refs.company;
    try expectSql(insert(schema.Company).values(&companies).onConflict(.{c.name}).merge(.{c.city}),
        "INSERT INTO t_company (name, city) VALUES ($1, $2), ($3, $4) ON CONFLICT (name) DO UPDATE SET city = EXCLUDED.city RETURNING id", &.{
        .{ .text = "a" }, .null, .{ .text = "b" }, .{ .text = "x" },
    });
    try expectSql(delete(schema.UserRole).entity(.{ .user_id = 1, .role_id = 2 }), "DELETE FROM t_user_role AS t0 WHERE t0.user_id = $1 AND t0.role_id = $2", &.{
        .{ .int = 1 }, .{ .int = 2 },
    });

    var db: testing.FakeDb = .{ .responses = &.{ &.{}, &.{} } };
    try std.testing.expectEqual(null, try from(User).find(&db, arena, 7));
    try std.testing.expectEqualStrings("SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0 WHERE t0.id = $1 LIMIT $2", db.sqls[0]);
    _ = try from(schema.UserRole).find(&db, arena, .{ .user_id = 1, .role_id = 2 });
    try std.testing.expectEqualStrings("SELECT t0.user_id, t0.role_id FROM t_user_role t0 WHERE t0.user_id = $1 AND t0.role_id = $2 LIMIT $3", db.sqls[1]);
}

test "链式：写入（insert / update 带算术 / delete），条件全被跳过的 update 拒绝执行" {
    const u = refs.user;
    try expectSql(insert(User).values(.{ .name = "ann", .age = @as(i32, 30), .created_at = @as(i64, 1) }),
        "INSERT INTO t_user (name, age, created_at) VALUES ($1, $2, $3) RETURNING id", &.{ .{ .text = "ann" }, .{ .int = 30 }, .{ .int = 1 } });
    try expectSql(update(User).set(.{ .name = "bob", .age = u.age.plus(1) }).where(.{u.id.eq(7)}),
        "UPDATE t_user AS t0 SET name = $1, age = (t0.age + $2) WHERE t0.id = $3", &.{ .{ .text = "bob" }, .{ .int = 1 }, .{ .int = 7 } });
    try expectSql(delete(User).where(.{u.posts().none(.{})}),
        "DELETE FROM t_user AS t0 WHERE NOT EXISTS (SELECT 1 FROM t_post t1 WHERE t1.user_id = t0.id)", &.{});

    // upsert：冲突时什么都不做，或用这次的值覆盖几列
    try expectSql(insert(User).values(.{ .name = "ann", .created_at = @as(i64, 1) }).onConflict(.{u.id}).ignore(),
        "INSERT INTO t_user (name, created_at) VALUES ($1, $2) ON CONFLICT (id) DO NOTHING RETURNING id", &.{ .{ .text = "ann" }, .{ .int = 1 } });
    const c = refs.company;
    try expectSql(insert(schema.Company).values(.{ .name = "Acme", .city = "Hangzhou" }).onConflict(.{c.name}).merge(.{c.city}),
        "INSERT INTO t_company (name, city) VALUES ($1, $2) ON CONFLICT (name) DO UPDATE SET city = EXCLUDED.city RETURNING id", &.{ .{ .text = "Acme" }, .{ .text = "Hangzhou" } });

    const id: ?i64 = null;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.UnconditionalWrite, update(User).set(.{ .name = "x" }).where(.{if (id) |v| u.id.eq(v) else null}).render(.postgres, arena_state.allocator()));
}

test "sortBy：候选在编译期规划好，按请求里的键挑，排在静态 orderBy 前面；不认识的键报错" {
    const u = refs.user;
    var diag: Diag = .{};
    const cols = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0";
    // .all：实体的列
    try expectSql(try from(User).sortBy("-age,name", .all, &diag), cols ++ " ORDER BY t0.age DESC, t0.name", &.{});
    // 没给排序键：只有静态的；给了：动态的在前
    const q = from(User).orderBy(.{u.id});
    try expectSql(try q.sortBy("", .all, &diag), cols ++ " ORDER BY t0.id", &.{});
    try expectSql(try q.sortBy("age desc", .all, &diag), cols ++ " ORDER BY t0.age DESC, t0.id", &.{});
    // 自己列的候选：导航的列（多对一 JOIN 总在 FROM 里）、一对多的计数
    try expectSql(try from(User).sortBy("-posts,company", .{ .company = u.company().name, .posts = u.posts().count() }, &diag), cols ++
        " LEFT JOIN t_company t1 ON t1.id = t0.company_id ORDER BY (SELECT COUNT(*) FROM t_post t2 WHERE t2.user_id = t0.id) DESC, t1.name", &.{});
    // select 的结果：按列名排（和前端看到的字段名一致），嵌套对象的列不算
    const card = from(User).select(struct { id: i64, company: ?[]const u8 }, .{ .company = u.company().name }).limit(10);
    try expectSql(try card.sortBy("company", .all, &diag), "SELECT t0.id AS id, t1.name AS company FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id ORDER BY company LIMIT $1", &.{.{ .int = 10 }});
    try std.testing.expectError(error.InvalidRequest, card.sortBy("name", .all, &diag));
    try std.testing.expectFmt("cannot sort by 'name' (allowed: id, company)", "{f}", .{diag});
}

test "table：表头筛选、关键字、条件树、排序、分页走运行期规划；白名单以外的键、解析不了的值报错" {
    const u = refs.user;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    const req: TableRequest = .{
        .page = 2,
        .page_size = 5,
        .sort = "-age",
        .filters = &.{.{ .key = "company_id", .values = &.{ "1", "2" } }},
        .searches = &.{.{ .key = "name", .text = "a_b" }},
        .condition = "{\"any\":[{\"field\":\"age\",\"op\":\"between\",\"value\":[18,null]},{\"field\":\"age\",\"op\":\"isNull\"}]}",
    };
    const q = from(User).where(.{u.name.ne("x")}).orderBy(.{u.id});
    const allow = .{ .filterable = .all, .sortable = .all };
    var pgdb: testing.FakeDb = .{ .responses = &.{ &.{}, &.{&.{.{ .int = 7 }}} } };
    const page = try q.table(&pgdb, arena, req, allow, &diag);
    try std.testing.expectEqual(7, page.total);
    try std.testing.expectEqual(2, page.page);
    const conds = " WHERE t0.name <> $1 AND t0.company_id = ANY($2) AND t0.name LIKE '%' || $3 || '%' AND (t0.age >= $4 OR t0.age IS NULL)";
    try std.testing.expectEqualStrings("SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++ conds ++ " ORDER BY t0.age DESC, t0.id LIMIT $5 OFFSET $6", pgdb.sqls[0]);
    try std.testing.expectEqualDeep(&[_]orm.Value{
        .{ .text = "x" }, .{ .list = &.{ .{ .int = 1 }, .{ .int = 2 } } }, .{ .text = "a\\_b" }, .{ .int = 18 }, .{ .int = 5 }, .{ .int = 5 },
    }, pgdb.params[0]);
    try std.testing.expectEqualStrings("SELECT COUNT(*) AS v FROM t_user t0" ++ conds, pgdb.sqls[1]);
    // 同一个请求在 MySQL 上渲染一遍（记进日志给 test-sql 校验）；带了 total 时不再 COUNT
    var my: testing.Fake(.mysql) = .{ .responses = &.{&.{}} };
    var known = req;
    known.total = 7;
    _ = try q.table(&my, arena, known, allow, &diag);
    try std.testing.expectEqual(1, my.count);

    // select 的结果：键是字段名，条件用 select 里的那一项（这里是导航的列）
    const card = from(User).select(struct { id: i64, company: ?[]const u8 }, .{ .company = u.company().name });
    var pg2: testing.FakeDb = .{ .responses = &.{&.{}} };
    _ = try card.table(&pg2, arena, .{ .total = 0, .filters = &.{.{ .key = "company", .values = &.{"Acme"} }} }, allow, &diag);
    try std.testing.expectEqualStrings("SELECT t0.id AS id, t1.name AS company FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id WHERE t1.name = ANY($1) LIMIT $2 OFFSET $3", pg2.sqls[0]);

    // 白名单以外的键、解析不了的值、在数字列上搜关键字；不严格时忽略不认识的键
    var none: testing.FakeDb = .{ .responses = &.{&.{}} };
    try std.testing.expectError(error.InvalidRequest, card.table(&none, arena, .{ .filters = &.{.{ .key = "name", .values = &.{"a"} }} }, allow, &diag));
    try std.testing.expectFmt("cannot filter by 'name' (allowed: id, company)", "{f}", .{diag});
    try std.testing.expectError(error.InvalidRequest, q.table(&none, arena, .{ .filters = &.{.{ .key = "age", .values = &.{"old"} }} }, allow, &diag));
    try std.testing.expectFmt("'age' expects an integer, got 'old'", "{f}", .{diag});
    try std.testing.expectError(error.InvalidRequest, q.table(&none, arena, .{ .searches = &.{.{ .key = "age", .text = "1" }} }, allow, &diag));
    try std.testing.expectError(error.InvalidRequest, q.table(&none, arena, .{ .sort = "name" }, .{ .filterable = .all }, &diag));
    try std.testing.expectError(error.InvalidRequest, q.table(&none, arena, .{ .condition = "{\"field\":\"age\",\"op\":\"like\",\"value\":1}" }, allow, &diag));
    _ = try card.table(&none, arena, .{ .total = 0, .filters = &.{.{ .key = "name", .values = &.{"a"} }} }, .{ .filterable = .all, .strict = false }, &diag);
}

test "每个父项前 n 条 / 第一条：第二条查询里 ROW_NUMBER() OVER (PARTITION BY 关联列)，外面按编号过滤" {
    const u = refs.user;
    const p = u.posts().it;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Title = struct { title: []const u8 };
    const Card = struct { id: i64, top: []const Title, best: ?Title };
    var db: testing.FakeDb = .{ .responses = &.{
        // 主查询：id、两个 toList 的父键
        &.{ &.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 } }, &.{ .{ .int = 2 }, .{ .int = 2 }, .{ .int = 2 } } },
        // 第二条查询：title、__parent、__rn
        &.{ &.{ .{ .text = "a" }, .{ .int = 1 }, .{ .int = 1 } }, &.{ .{ .text = "b" }, .{ .int = 1 }, .{ .int = 2 } } },
        &.{&.{ .{ .text = "a" }, .{ .int = 1 }, .{ .int = 1 } }},
    } };
    const cards = try from(User).select(Card, .{
        .top = u.posts().orderBy(.{p.score.desc()}).limit(2).toList(.{}),
        .best = u.posts().orderBy(.{p.score.desc()}).first(.{}),
    }).toList(&db, arena);
    try std.testing.expectEqualStrings("SELECT * FROM (SELECT t0.title AS title, t0.user_id AS __parent," ++
        " ROW_NUMBER() OVER (PARTITION BY t0.user_id ORDER BY t0.score DESC) AS __rn FROM t_post t0 WHERE t0.user_id = ANY($1)) t_rn WHERE t_rn.__rn <= $2 ORDER BY t_rn.__rn", db.sqls[1]);
    try std.testing.expectEqualDeep(&[_]orm.Value{ .{ .list = &.{ .{ .int = 1 }, .{ .int = 2 } } }, .{ .int = 2 } }, db.params[1]);
    try std.testing.expectEqual(@as(i64, 1), db.params[2][1].int);
    try std.testing.expectEqual(2, cards[0].top.len);
    try std.testing.expectEqualStrings("a", cards[0].best.?.title);
    try std.testing.expectEqual(0, cards[1].top.len);
    try std.testing.expectEqual(null, cards[1].best);
    // MySQL 的写法也渲染一遍记进日志（test-sql 拿去 PREPARE）
    var my: testing.Fake(.mysql) = .{ .responses = &.{ &.{&.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 } }}, &.{}, &.{} } };
    _ = try from(User).select(Card, .{
        .top = u.posts().orderBy(.{p.score.desc()}).limit(2).toList(.{}),
        .best = u.posts().orderBy(.{p.score.desc()}).first(.{}),
    }).toList(&my, arena);
}

test "perGroup：每组前 n 条，查询自己的 orderBy / limit 在外层；分组查询和 perGroup 的 count 包一层数" {
    const p = refs.post;
    const top = from(schema.Post).perGroup(.{p.user_id}, .{p.score.desc()}, 2).orderBy(.{p.id}).limit(10);
    try expectSql(top, "SELECT * FROM (SELECT t0.id, t0.user_id, t0.title, t0.score, ROW_NUMBER() OVER (PARTITION BY t0.user_id ORDER BY t0.score DESC) AS __rn," ++
        " t0.id AS __o0 FROM t_post t0) t_rn WHERE t_rn.__rn <= $1 ORDER BY t_rn.__o0 LIMIT $2", &.{ .{ .int = 2 }, .{ .int = 10 } });

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db: testing.FakeDb = .{ .responses = &.{ &.{&.{.{ .int = 3 }}}, &.{&.{.{ .int = 2 }}} } };
    try std.testing.expectEqual(3, try top.count(&db, arena));
    try std.testing.expectEqualStrings("SELECT COUNT(*) AS v FROM (SELECT * FROM (SELECT 1 AS v, ROW_NUMBER() OVER (PARTITION BY t0.user_id ORDER BY t0.score DESC) AS __rn" ++
        " FROM t_post t0) t_rn WHERE t_rn.__rn <= $1 ORDER BY t_rn.__rn) t_g", db.sqls[0]);
    try std.testing.expectEqual(2, try from(schema.Post).groupBy(.{p.user_id}).count(&db, arena));
    try std.testing.expectEqualStrings("SELECT COUNT(*) AS v FROM (SELECT 1 AS v FROM t_post t0 GROUP BY t0.user_id) t_g", db.sqls[1]);
    // MySQL 的写法记进日志（test-sql 拿去 PREPARE）
    var my: testing.Fake(.mysql) = .{ .responses = &.{ &.{&.{.{ .int = 3 }}}, &.{&.{.{ .int = 2 }}} } };
    _ = try top.count(&my, arena);
    _ = try from(schema.Post).groupBy(.{p.user_id}).count(&my, arena);
}

test "descendantsOf / ancestorsOf：WITH RECURSIVE 取下级 / 上级，根表限定在找到的行里，其余写法不变" {
    const d = refs.dept;
    const cols = "SELECT t0.id, t0.parent_id, t0.name FROM t_dept t0";
    try expectSql(descendantsOf(schema.Dept, 1, .{ .max_depth = 3 }).where(.{d.name.ne("x")}), "WITH RECURSIVE t_tree (node, depth) AS (SELECT t1.id, 1 FROM t_dept t1 WHERE t1.parent_id = $1" ++
        " UNION ALL SELECT t2.id, t_tree.depth + 1 FROM t_dept t2 INNER JOIN t_tree ON t2.parent_id = t_tree.node WHERE t_tree.depth < $2) " ++ cols ++
        " WHERE t0.name <> $3 AND t0.id IN (SELECT node FROM t_tree)", &.{ .{ .int = 1 }, .{ .int = 3 }, .{ .text = "x" } });
    try expectSql(ancestorsOf(schema.Dept, 5, .{}), "WITH RECURSIVE t_tree (node, depth) AS (SELECT t1.parent_id, 1 FROM t_dept t1 WHERE t1.id = $1 AND t1.parent_id IS NOT NULL" ++
        " UNION ALL SELECT t2.parent_id, t_tree.depth + 1 FROM t_dept t2 INNER JOIN t_tree ON t2.id = t_tree.node WHERE t_tree.depth < $2 AND t2.parent_id IS NOT NULL) " ++ cols ++
        " WHERE t0.id IN (SELECT node FROM t_tree)", &.{ .{ .int = 5 }, .{ .int = 100 } });
    // 导航、计数、分页照常能用
    try expectSql(descendantsOf(schema.Dept, 1, .{}).select(struct { name: []const u8, parent: ?[]const u8 }, .{ .parent = d.parent().name }).orderBy(.{d.name}),
        "WITH RECURSIVE t_tree (node, depth) AS (SELECT t2.id, 1 FROM t_dept t2 WHERE t2.parent_id = $1 UNION ALL SELECT t3.id, t_tree.depth + 1 FROM t_dept t3" ++
        " INNER JOIN t_tree ON t3.parent_id = t_tree.node WHERE t_tree.depth < $2) SELECT t0.name AS name, t1.name AS parent FROM t_dept t0" ++
        " LEFT JOIN t_dept t1 ON t1.id = t0.parent_id WHERE t0.id IN (SELECT node FROM t_tree) ORDER BY t0.name", &.{ .{ .int = 1 }, .{ .int = 100 } });
}

test "数据权限：条件按语句种类加在表出现的地方，常量是字面量、当前用户来自上下文；without(.data_scope) 关掉；ctxValue 在普通查询里也能用" {
    const dt = refs.doc;
    const u = refs.user;
    const ctx = .{ .user_id = @as(i64, 7) };
    const expectSqlWith = testing.expectSqlWith;
    const cols = "SELECT t0.id, t0.owner_id, t0.title, t0.public FROM t_doc t0";
    // 查：自己的或公开的；改、删：只有自己的
    try expectSqlWith(from(schema.Doc).where(.{dt.title.eq("a")}), ctx, cols ++ " WHERE t0.title = $1 AND (t0.owner_id = $2 OR t0.public = TRUE)", &.{ .{ .text = "a" }, .{ .int = 7 } });
    try expectSqlWith(update(schema.Doc).set(.{ .title = "b" }).where(.{dt.id.eq(1)}), ctx, "UPDATE t_doc AS t0 SET title = $1 WHERE t0.id = $2 AND t0.owner_id = $3", &.{
        .{ .text = "b" }, .{ .int = 1 }, .{ .int = 7 },
    });
    try expectSqlWith(delete(schema.Doc).where(.{dt.id.eq(1)}), ctx, "DELETE FROM t_doc AS t0 WHERE t0.id = $1 AND t0.owner_id = $2", &.{ .{ .int = 1 }, .{ .int = 7 } });
    // 关掉：单条语句 / 整个执行器（管理员的路径）
    try expectSql(from(schema.Doc).without(.data_scope), cols, &.{});
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var fake: testing.FakeDb = .{};
    try std.testing.expectEqualStrings(cols, (try from(schema.Doc).render(fake.without(.data_scope), arena_state.allocator())).sql);
    // 上下文的值在普通查询里
    try expectSqlWith(from(User).where(.{u.id.eq(ctxValue(.user_id))}), ctx, "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0 WHERE t0.id = $1", &.{.{ .int = 7 }});
}

/// 审计钩子的测试上下文：记下事件；fail 时返回错误（写入跟着失败）
const AuditCtx = struct {
    tenant_id: i64,
    user_id: i64,
    events: *std.ArrayList(WriteEvent),
    fail: bool = false,

    pub fn onWrite(ctx: AuditCtx, db: anytype, ev: WriteEvent) !void {
        // 钩子拿到的是去掉上下文的执行器：在它上面写不会再触发钩子
        comptime std.debug.assert(@TypeOf(db) == *testing.FakeDb);
        if (ctx.fail) return error.Denied;
        try ctx.events.append(ev.arena, ev);
    }
};

test "写入后的审计事件：种类（软删除单列）、表、影响的行数、主键；钩子返回错误时写入失败" {
    const n = refs.note;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var events: std.ArrayList(WriteEvent) = .empty;
    var fake: testing.FakeDb = .{ .responses = &.{ &.{&.{}}, &.{&.{}}, &.{&.{}}, &.{&.{.{ .int = 9 }}}, &.{&.{}} } };
    const db = fake.with(AuditCtx{ .tenant_id = 1, .user_id = 42, .events = &events });
    _ = try update(schema.Note).set(.{ .title = "x" }).where(.{n.id.eq(1)}).execute(db, arena);
    _ = try delete(schema.Note).where(.{n.id.eq(1)}).execute(db, arena);
    const row: schema.Note = .{ .id = 5, .tenant_id = 0, .folder_id = 1, .title = "c", .version = 3, .token = "", .created_by = 0, .created_at = 0, .updated_at = null, .deleted_at = null };
    _ = try update(schema.Note).entity(row).execute(db, arena);
    try std.testing.expectEqual(9, try insert(schema.Folder).values(.{ .name = "f" }).returnId(db, arena));
    try std.testing.expectEqual(4, events.items.len);
    try std.testing.expectEqual(WriteEvent.Kind.update, events.items[0].kind);
    try std.testing.expectEqualStrings("t_note", events.items[0].table);
    try std.testing.expectEqual(1, events.items[0].affected);
    try std.testing.expect(std.mem.startsWith(u8, events.items[0].sql, "UPDATE t_note"));
    try std.testing.expectEqual(WriteEvent.Kind.soft_delete, events.items[1].kind);
    try std.testing.expectEqual(@as(i64, 5), events.items[2].key[0].int);
    try std.testing.expectEqual(WriteEvent.Kind.insert, events.items[3].kind);
    try std.testing.expectEqualStrings("t_folder", events.items[3].table);
    try std.testing.expectEqual(@as(i64, 9), events.items[3].key[0].int);
    const failing = fake.with(AuditCtx{ .tenant_id = 1, .user_id = 42, .events = &events, .fail = true });
    try std.testing.expectError(error.Denied, update(schema.Note).set(.{ .title = "y" }).where(.{n.id.eq(1)}).execute(failing, arena));
}

/// 执行器的上下文：当前租户 7、当前用户 42
const test_ctx = .{ .tenant_id = @as(i64, 7), .user_id = @as(i64, 42) };
const note_cols = "SELECT t0.id, t0.tenant_id, t0.folder_id, t0.title, t0.version, t0.token, t0.created_by, t0.created_at, t0.updated_at, t0.deleted_at FROM t_note t0";
const now_ms = "CAST(EXTRACT(EPOCH FROM now()) * 1000 AS bigint)";

test "租户：条件加在根表、JOIN 的 ON、子查询，值取执行器的上下文；without 关掉；forUpdate" {
    const n = refs.note;
    const f = refs.folder;
    const expectSqlWith = testing.expectSqlWith;
    try expectSqlWith(from(schema.Note).where(.{n.title.eq("a")}), test_ctx, note_cols ++ " WHERE t0.title = $1 AND t0.deleted_at IS NULL AND t0.tenant_id = $2", &.{
        .{ .text = "a" }, .{ .int = 7 },
    });
    try expectSqlWith(from(schema.Note).where(.{n.folder().name.eq("x")}), test_ctx, note_cols ++
        " LEFT JOIN t_folder t1 ON t1.id = t0.folder_id AND t1.tenant_id = $1 WHERE t1.name = $2 AND t0.deleted_at IS NULL AND t0.tenant_id = $3", &.{
        .{ .int = 7 }, .{ .text = "x" }, .{ .int = 7 },
    });
    const q = from(schema.Folder).where(.{f.notes().any(.{f.notes().it.title.eq("a")})});
    try expectSqlWith(q, test_ctx, "SELECT t0.id, t0.tenant_id, t0.name FROM t_folder t0" ++
        " WHERE EXISTS (SELECT 1 FROM t_note t1 WHERE t1.folder_id = t0.id AND t1.deleted_at IS NULL AND t1.tenant_id = $1 AND t1.title = $2) AND t0.tenant_id = $3", &.{
        .{ .int = 7 }, .{ .text = "a" }, .{ .int = 7 },
    });
    // 单条语句关掉；执行器关掉（db.without）不用上下文
    try expectSql(q.without(.tenant), "SELECT t0.id, t0.tenant_id, t0.name FROM t_folder t0" ++
        " WHERE EXISTS (SELECT 1 FROM t_note t1 WHERE t1.folder_id = t0.id AND t1.deleted_at IS NULL AND t1.title = $1)", &.{.{ .text = "a" }});
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: testing.FakeDb = .{};
    try std.testing.expectEqualStrings("SELECT t0.id, t0.tenant_id, t0.name FROM t_folder t0", (try from(schema.Folder).render(fake.without(.tenant), arena)).sql);

    try expectSqlWith(from(schema.Folder).where(.{f.id.eq(1)}).forUpdate(), test_ctx, "SELECT t0.id, t0.tenant_id, t0.name FROM t_folder t0 WHERE t0.id = $1 AND t0.tenant_id = $2 FOR UPDATE OF t0", &.{
        .{ .int = 1 }, .{ .int = 7 },
    });
}

test "自动填列、乐观锁、软删除的删除：规划器按实体声明改写增删改" {
    const n = refs.note;
    const expectSqlWith = testing.expectSqlWith;
    // insert：租户从上下文、版本 0、on_insert（上下文的 user_id、库里的时间、实体上的函数）
    try expectSqlWith(insert(schema.Note).values(.{ .folder_id = @as(i64, 1), .title = "a" }), test_ctx, "INSERT INTO t_note (folder_id, title, tenant_id, version, created_by, created_at, token)" ++
        " VALUES ($1, $2, $3, 0, $4, " ++ now_ms ++ ", $5) RETURNING id", &.{
        .{ .int = 1 }, .{ .text = "a" }, .{ .int = 7 }, .{ .int = 42 }, .{ .text = "tok-42" },
    });
    // 关掉租户过滤时可以自己写租户列
    try expectSql(insert(schema.Folder).without(.tenant).values(.{ .tenant_id = @as(i64, 9), .name = "x" }), "INSERT INTO t_folder (tenant_id, name) VALUES ($1, $2) RETURNING id", &.{
        .{ .int = 9 }, .{ .text = "x" },
    });
    // update：on_update、版本加一；过滤条件加在后面
    try expectSqlWith(update(schema.Note).set(.{ .title = "b" }).where(.{n.id.eq(1)}), test_ctx, "UPDATE t_note AS t0 SET title = $1, updated_at = " ++ now_ms ++
        ", version = version + 1 WHERE t0.id = $2 AND t0.deleted_at IS NULL AND t0.tenant_id = $3", &.{
        .{ .text = "b" }, .{ .int = 1 }, .{ .int = 7 },
    });
    // 按主键整行更新：不碰租户、on_insert、软删除列，带版本条件
    const row: schema.Note = .{ .id = 5, .tenant_id = 0, .folder_id = 1, .title = "c", .version = 3, .token = "", .created_by = 0, .created_at = 0, .updated_at = null, .deleted_at = null };
    try expectSqlWith(update(schema.Note).entity(row), test_ctx, "UPDATE t_note AS t0 SET folder_id = $1, title = $2, updated_at = " ++ now_ms ++
        ", version = version + 1 WHERE t0.id = $3 AND t0.version = $4 AND t0.deleted_at IS NULL AND t0.tenant_id = $5", &.{
        .{ .int = 1 }, .{ .text = "c" }, .{ .int = 5 }, .{ .int = 3 }, .{ .int = 7 },
    });
    // 删除改写成软删除（版本一起换），hardDelete 是物理删除
    try expectSqlWith(delete(schema.Note).where(.{n.id.eq(1)}), test_ctx, "UPDATE t_note AS t0 SET deleted_at = " ++ now_ms ++
        ", version = version + 1 WHERE t0.id = $1 AND t0.deleted_at IS NULL AND t0.tenant_id = $2", &.{ .{ .int = 1 }, .{ .int = 7 } });
    try expectSqlWith(delete(schema.Note).hardDelete().where(.{n.id.eq(1)}), test_ctx, "DELETE FROM t_note AS t0 WHERE t0.id = $1 AND t0.tenant_id = $2", &.{ .{ .int = 1 }, .{ .int = 7 } });
    try expectSqlWith(delete(schema.Note).entity(row), test_ctx, "UPDATE t_note AS t0 SET deleted_at = " ++ now_ms ++
        ", version = version + 1 WHERE t0.id = $1 AND t0.version = $2 AND t0.deleted_at IS NULL AND t0.tenant_id = $3", &.{ .{ .int = 5 }, .{ .int = 3 }, .{ .int = 7 } });

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: testing.FakeDb = .{ .responses = &.{&.{}} };
    // 只剩过滤条件不算有条件
    try std.testing.expectError(error.UnconditionalWrite, update(schema.Note).set(.{ .title = "x" }).render(fake.with(test_ctx), arena));
    // 带版本条件的写入改到 0 行
    try std.testing.expectError(error.VersionConflict, update(schema.Note).entity(row).execute(fake.with(test_ctx), arena));
}
