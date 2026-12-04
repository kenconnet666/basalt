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
//! 条件的结构编译期已知，降到 orm.zig 的 IR，由 sql.zig 在编译期规划成模板（方言取自执行器的类型）。
//! 方法的返回类型用到才分析：层数不限，ZLS 能补全。

const std = @import("std");
const orm = @import("orm.zig");
const sql = @import("sql.zig");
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

// Text / Num / Basic / Agg 的比较、IN、空值、排序方法各写一份，不用「声明 = 函数」的别名共用：
// ZLS 0.17.0 在链式表达式的结果上（`u.age.plus(1).`）会丢掉第一个别名的补全（别名写成 `Ops(Self).eq` 或
// `shared.eq` 都一样，test-completion 抓到的），直接定义的方法没有这个问题。

/// 文本：比较、LIKE 家族（startsWith / endsWith / contains 按字面找，参数里的 % _ 转义；like 是原样的模式）、字符串函数。
pub fn Text(comptime S: type) type {
    return struct {
        s: S = undefined,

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
    };
}

/// 数字：比较、区间、算术、聚合。
pub fn Num(comptime S: type) type {
    return struct {
        s: S = undefined,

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
    };
}

/// 时间：比较、区间、排序、count / max / min（日期函数以后加在这里）。
pub fn Time(comptime S: type) type {
    return struct {
        s: S = undefined,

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
        .count => i64,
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
    return struct {
        l: L,

        const Self = @This();
        pub const ColType = AggType(op, L.ColType);
        pub const what = @tagName(op) ++ "(" ++ L.what ++ ")";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            if (L == AllRows) return .{ .agg = .{ .op = op, .arg = null } };
            return .{ .agg = .{ .op = op, .arg = orm.box(orm.Expr, L.operand(deeper(src, &.{"l"}), lw)) } };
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
            } };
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

pub fn Cmp(comptime op: orm.CmpOp, comptime L: type, comptime R: type) type {
    return struct {
        l: L,
        r: R,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            const lhs = L.operand(deeper(src, &.{"l"}), lw);
            if (R == @TypeOf(null)) return .{ .is_null = .{ .e = orm.box(orm.Expr, lhs), .negated = op == .ne } };
            // 列和列（子查询里也可以是外层的列）、列和算术式比较
            if (isOperand(R)) {
                orm.checkOperand(L.ColType, R.ColType, L.what);
                return orm.cmp(op, lhs, R.operand(deeper(src, &.{"r"}), lw));
            }
            orm.checkOperand(L.ColType, R, L.what);
            // 和可空的值比：值是 null 时 `列 = NULL` 永远不成立，多半是写错了（easy-query-ts 在运行期拒绝，这边编译期）
            if (@typeInfo(R) == .optional) @compileError(L.what ++ ": comparing with an optional value (" ++ @typeName(R) ++ "); NULL never compares equal. Use isNull() / isNotNull(), or drop the condition with `if (x) |v| col.eq(v) else null`");
            // startsWith / endsWith / contains 按字面找：模式在参数里拼好（转义 % _），SQL 是 `LIKE $n`
            const pat: orm.Pattern = switch (op) {
                .starts_with => .prefix,
                .ends_with => .suffix,
                .contains => .contains,
                else => .none,
            };
            if (pat != .none) return orm.cmp(.like, lhs, lw.pattern(deeper(src, &.{"r"}), pat));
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
            // 运行期的切片：整个切片是一个数组参数（PG `= ANY($n)`，MySQL 渲染时展开），空切片一行都不匹配
            if (comptime ElemOf(R)) |Elem| {
                orm.checkOperand(L.ColType, Elem, L.what ++ " in");
                const e = orm.cmp(.eq_any, L.operand(deeper(src, &.{"l"}), lw), lw.list(deeper(src, &.{"r"})));
                return if (negated) .{ .not = orm.box(orm.Expr, e) } else e;
            }
            var items: []const orm.Expr = &.{};
            for (@typeInfo(R).@"struct".field_names) |i| {
                orm.checkOperand(L.ColType, Norm(@FieldType(R, i)), L.what ++ " in");
                items = items ++ &[_]orm.Expr{lw.param(deeper(src, &.{ "r", i }))};
            }
            return .{ .in_list = .{ .e = orm.box(orm.Expr, L.operand(deeper(src, &.{"l"}), lw)), .items = items, .negated = negated } };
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
pub fn ManyOf(comptime Owner: type, comptime Target: type, comptime scope: []const u8, comptime p: []const u8, comptime name: []const u8, comptime It: type) type {
    return ManyQ(Owner, Target, scope, p, name, It, Empty, Empty, void);
}

/// 一对多子查询的作用域名：从根开始的一对多路径
pub fn innerScope(comptime scope: []const u8, comptime p: []const u8, comptime name: []const u8) []const u8 {
    return scope ++ "/" ++ orm.joinPath(p, name);
}

pub fn ManyQ(
    comptime Owner: type,
    comptime Target: type,
    comptime scope: []const u8,
    comptime p: []const u8,
    comptime name: []const u8,
    comptime It: type,
    comptime W: type,
    comptime O: type,
    /// 每个父项最多取几条（limit / first）：void 是不限，u32 是限了（条数是运行期的值 lim）
    comptime L: type,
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
        pub const relation: orm.Relation = orm.relationOf(orm.EntityAt(Owner, ""), name).?;
        pub const meta: *const orm.Rel = orm.relMeta(Owner, name);
        pub const inner = innerScope(scope, p, name);
        pub const outer_scope = scope;
        pub const outer_path = p;
        pub const Where = W;
        pub const Order = O;

        pub fn where(self: Self, conds: anytype) ManyQ(Owner, Target, scope, p, name, It, struct { W, @TypeOf(conds) }, O, L) {
            return .{ .w = .{ self.w, conds }, .o = self.o, .lim = self.lim };
        }

        pub fn orderBy(self: Self, items: anytype) ManyQ(Owner, Target, scope, p, name, It, W, @TypeOf(items), L) {
            return .{ .w = self.w, .o = items, .lim = self.lim };
        }

        /// 每个父项最多取 n 条（按 orderBy 的顺序），接 toList：`u.posts().orderBy(.{p.score.desc()}).limit(3).toList(.{})`。
        /// 第二条查询里用 ROW_NUMBER() OVER (PARTITION BY 关联列)，不是每个父项一条查询
        pub fn limit(self: Self, n: u32) ManyQ(Owner, Target, scope, p, name, It, W, O, u32) {
            return .{ .w = self.w, .o = self.o, .lim = n };
        }

        /// 每个父项的第一条（按 orderBy），结果里的字段声明成 `?SomeView`（没有子项时是 null）
        pub fn first(self: Self, shape: anytype) Include(ManyQ(Owner, Target, scope, p, name, It, W, O, u32), @TypeOf(shape), true) {
            return .{ .m = .{ .w = self.w, .o = self.o, .lim = 1 }, .shape = shape };
        }

        pub fn any(self: Self, conds: anytype) Exists(Self, @TypeOf(conds), false) {
            return .{ .m = self, .conds = conds };
        }

        pub fn none(self: Self, conds: anytype) Exists(Self, @TypeOf(conds), true) {
            return .{ .m = self, .conds = conds };
        }

        pub fn count(self: Self) Num(CountSrc(Self)) {
            return .{ .s = .{ .m = self } };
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

        pub fn toList(self: Self, shape: anytype) Include(Self, @TypeOf(shape), false) {
            return .{ .m = self, .shape = shape };
        }

        /// 相关子查询：本导航上 where 的条件（src 是这个导航的值在 args 里的路径）
        pub fn sub(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Sub {
            if (L != void) @compileError("limit(n) on '" ++ name ++ "' only applies to toList / first, not to any / none / count / aggregates");
            return .{ .scope = inner, .outer_scope = scope, .outer_path = p, .relation = name, .cond = lowerAll(W, deeper(src, &.{"w"}), lw) };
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

/// one：字段是 `?Child`（first），否则是 `[]const Child`
const IncludeInfo = struct { field: []const u8, Inc: type, Child: type, src: []const []const u8, key_as: []const u8, one: bool = false };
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
            const key_as = "__k_" ++ name;
            cols = cols ++ &[_]orm.Column{.{ .e = orm.col(Nav.outer_scope, Nav.outer_path, Nav.relation.from), .as = key_as }};
            incs = incs ++ &[_]IncludeInfo{.{ .field = name, .Inc = F, .Child = Child, .src = s, .key_as = key_as, .one = F.one }};
        } else if (nested) {
            // 嵌套对象：沿多对一走一步，字段按同样的规则取（映射里可以给一个子映射）
            const fk_nullable = @typeInfo(@FieldType(Owner, rel.?.from)) == .optional;
            if (fk_nullable and @typeInfo(FT) != .optional) @compileError(what ++ " is " ++ @typeName(FT) ++ " but " ++ rel.?.from ++ " may be NULL; declare it as ?" ++ @typeName(FT));
            if (@typeInfo(FT) == .optional) cols = cols ++ &[_]orm.Column{.{ .e = orm.col(scope, path, rel.?.from), .as = "__n_" ++ prefix ++ name }};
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
        } else if (@hasField(Owner, name)) {
            checkField(FT, @FieldType(Owner, name), what);
            cols = cols ++ &[_]orm.Column{.{ .e = orm.col(scope, path, name), .as = prefix ++ name }};
        } else @compileError(what ++ " is not in the select mapping and " ++ @typeName(Owner) ++ " has no column with that name");
    }
    return .{ .columns = cols, .includes = incs };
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

/// 显式 join：`r` 是带别名的引用（`refs.post.as("p")`），`on` 是条件元组。
pub fn Join(comptime kind: orm.JoinKind, comptime R: type, comptime On: type) type {
    return struct {
        r: R,
        on: On,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.JoinSpec {
            if (@typeInfo(R) != .@"struct" or !@hasDecl(R, "Entity")) @compileError("join needs a table reference such as refs.post.as(\"p\")");
            const c = @FieldType(R, @typeInfo(R).@"struct".field_names[0]).operand(&.{}, lw).col;
            if (c.path.len != 0) @compileError("join needs a table reference such as refs.post.as(\"p\"), not a navigation");
            return .{ .kind = kind, .table = orm.tableOf(R.Entity), .scope = c.scope, .on = lowerAll(On, deeper(src, &.{"on"}), lw) };
        }
    };
}

/// 多次 join 叠成 `struct { 前面的, 这一个 }`，展平成列表
fn lowerJoins(comptime J: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.JoinSpec {
    if (J == Empty) return &.{};
    return lowerJoins(@FieldType(J, "0"), deeper(src, &.{"0"}), lw) ++ &[_]orm.JoinSpec{@FieldType(J, "1").lower(deeper(src, &.{"1"}), lw)};
}

fn leftScopes(comptime joins: []const orm.JoinSpec) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (joins) |j| if (j.kind == .left) {
        out = out ++ &[_][]const u8{j.scope};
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
/// 条件是「关联列 = ANY(父键数组)」加导航上的 where，排序用导航上的 orderBy。
fn childPlan(comptime inc: IncludeInfo, comptime filters: orm.Filters) Plan {
    const M = inc.Inc.Nav;
    var lw: orm.Lower = .{};
    const shape = lowerDto(inc.Child, inc.Inc.Shape, M.Element, M.inner, "", "", deeper(inc.src, &.{"shape"}), &.{}, &lw);
    // 父键：一对多在元素上，多对多在中间表上
    const m2m = M.relation.Through != void;
    const key = if (m2m) orm.col(M.inner, orm.through_path, M.relation.through_from) else orm.col(M.inner, "", M.relation.to);
    const where = &[_]orm.Expr{orm.cmp(.eq_any, key, lw.param(&.{"__keys"}))} ++ lowerAll(M.Where, deeper(inc.src, &.{ "m", "w" }), &lw);
    const order = lowerOrder(M.Order, deeper(inc.src, &.{ "m", "o" }), &lw);
    // 每个父项前 n 条：按父键分组、按导航的 orderBy 编号，规划器外面包一层只留编号 <= n 的
    const per_group: ?orm.SelectSpec.PerGroup = if (M.Limit != void) .{ .partition = &.{key}, .order = order, .limit = lw.param(deeper(inc.src, &.{ "m", "lim" })) } else null;
    return .{ .spec = .{
        .table = orm.tableOf(M.Element),
        .root_scope = M.inner,
        .via = if (m2m) M.meta else null,
        .columns = shape.columns ++ &[_]orm.Column{.{ .e = key, .as = "__parent" }},
        .where = where,
        // 有每个父项前 n 条时顺序在编号里（外层按 __rn 排，每个父项内就是导航的 orderBy）
        .order_by = if (per_group != null) &.{} else order,
        .filters = filters,
        .per_group = per_group,
    }, .srcs = lw.srcs, .includes = shape.includes };
}

/// 一条查询的编译期产物：IR、参数从哪取、要另外跑的 toList（第二条查询）
const Plan = struct {
    spec: orm.SelectSpec,
    srcs: []const orm.Src,
    includes: []const IncludeInfo = &.{},
    /// sortBy 的候选名（和 spec.sorts 一一对应）
    sort_keys: []const []const u8 = &.{},

    /// 按方言和执行器的过滤开关规划好的模板
    fn template(comptime plan: Plan, comptime env: Env) sql.Template {
        var spec = plan.spec;
        spec.filters = spec.filters.both(env.filters);
        spec.params = plan.srcs.len;
        return sql.compile(spec, env.d);
    }

    fn render(comptime plan: Plan, comptime env: Env, args: anytype, ctx: anytype, arena: std.mem.Allocator) !sql.Statement {
        const t = comptime plan.template(env);
        const vals = try values(arena, plan.srcs, args) ++ try ctxValues(arena, t.ctx, void, ctx);
        return sql.render(arena, t, &vals);
    }
};

/// 增删改的编译期产物。entity：实体类型（on_insert / on_update 里的函数在它上）；
/// versioned：带了乐观锁的版本条件，改到 0 行是 error.VersionConflict
const WritePlan = struct {
    spec: orm.WriteSpec,
    srcs: []const orm.Src,
    entity: type,
    versioned: bool = false,

    fn template(comptime plan: WritePlan, comptime env: Env) sql.Template {
        var spec = plan.spec;
        spec.filters = spec.filters.both(env.filters);
        spec.params = plan.srcs.len;
        return sql.compileWrite(spec, env.d);
    }

    fn render(comptime plan: WritePlan, comptime env: Env, args: anytype, ctx: anytype, arena: std.mem.Allocator) !sql.Statement {
        const t = comptime plan.template(env);
        const extra = try ctxValues(arena, t.ctx, plan.entity, ctx);
        if (plan.spec.batch) {
            // 多行 insert：每行按同一组 Src 取值（Src 的路径从 `v` 起，这里的 v 是一行），上下文的值每行一样
            const rows = try arena.alloc([]const orm.Value, args.v.len);
            for (rows, args.v) |*r, row| {
                const vals = try values(arena, plan.srcs, .{ .v = row }) ++ extra;
                r.* = try arena.dupe(orm.Value, &vals);
            }
            return sql.renderRows(arena, t, rows);
        }
        const vals = try values(arena, plan.srcs, args) ++ extra;
        return sql.render(arena, t, &vals);
    }
};

/// 按什么渲染：方言，和执行器关掉的过滤条件
const Env = struct { d: sql.Dialect, filters: orm.Filters = .{} };

/// 语句的 render(target, arena)：target 是方言（`.postgres`），或执行器（按它的方言、过滤开关和上下文，就是在它上执行的那句）
fn renderTo(comptime plan: anytype, target: anytype, args: anytype, arena: std.mem.Allocator) !sql.Statement {
    const T = @TypeOf(target);
    if (T == @EnumLiteral() or T == sql.Dialect) return plan.render(.{ .d = target }, args, struct {}{}, arena);
    return plan.render(comptime envOf(T), args, ctxOf(target), arena);
}

fn Base(comptime Db: type) type {
    return if (@typeInfo(Db) == .pointer) @typeInfo(Db).pointer.child else Db;
}

/// 执行器的方言（类型上的 `pub const dialect`，编译期选定，模板按它规划）和关掉的过滤条件（`db.without(…)`）
fn envOf(comptime Db: type) Env {
    const T = Base(Db);
    if (!@hasDecl(T, "dialect")) @compileError(@typeName(T) ++ " needs `pub const dialect: sql.Dialect` (.postgres / .mysql)");
    return .{ .d = T.dialect, .filters = if (@hasDecl(T, "filters") and @TypeOf(T.filters) == orm.Filters) T.filters else .{} };
}

fn dialectOf(comptime Db: type) sql.Dialect {
    return envOf(Db).d;
}

fn CtxOf(comptime Db: type) type {
    return if (@hasField(Base(Db), "ctx")) @FieldType(Base(Db), "ctx") else struct {};
}

/// 执行器的上下文（`db.with(…)` 给的），没有就是空的
fn ctxOf(db: anytype) CtxOf(@TypeOf(db)) {
    return if (comptime @hasField(Base(@TypeOf(db)), "ctx")) db.ctx else .{};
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
        try listAt(arena, args, s.path)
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
    return valueAt(arena, @field(v, path[0]), path[1..]);
}

/// 同 valueAt，路径尽头是切片：每个元素各自编码，合成一个 `.list`
fn listAt(arena: std.mem.Allocator, v: anytype, comptime path: []const []const u8) !orm.Value {
    if (path.len == 0) {
        const out = try arena.alloc(orm.Value, v.len);
        for (v, out) |x, *o| o.* = try orm.types.encode(arena, x);
        return .{ .list = out };
    }
    if (comptime std.mem.eql(u8, path[0], "?")) return if (v) |x| listAt(arena, x, path[1..]) else .null;
    return listAt(arena, @field(v, path[0]), path[1..]);
}

fn presentAt(v: anytype, comptime path: []const []const u8) bool {
    if (path.len == 0) return v != null;
    if (comptime std.mem.eql(u8, path[0], "?")) return if (v) |x| presentAt(x, path[1..]) else false;
    return presentAt(@field(v, path[0]), path[1..]);
}

/// 第二条查询的参数：和根查询同一份值（形状、导航上的 where 都在里面），再加一个父键数组。
fn WithKeys(comptime Root: type) type {
    const info = @typeInfo(Root).@"struct";
    const attrs: []const std.lang.Type.Struct.FieldAttributes = info.field_attrs;
    const names = info.field_names ++ &[_][:0]const u8{"__keys"};
    const types: [names.len]type = (info.field_types ++ &[_]type{[]const orm.Value})[0..names.len].*;
    const all_attrs: [names.len]std.lang.Type.Struct.FieldAttributes = (attrs ++ &[_]std.lang.Type.Struct.FieldAttributes{.{}})[0..names.len].*;
    return @Struct(.auto, null, names, &types, &all_attrs);
}

fn withKeys(root: anytype, keys: []const orm.Value) WithKeys(@TypeOf(root)) {
    var out: WithKeys(@TypeOf(root)) = undefined;
    const info = @typeInfo(@TypeOf(root)).@"struct";
    inline for (info.field_names, info.field_attrs) |f, a| if (!a.@"comptime") {
        @field(out, f) = @field(root, f);
    };
    out.__keys = keys;
    return out;
}

// ───────── 查询 ─────────

/// 请求不对（sortBy、table）和运行期规划失败的原因
pub const Diag = sql.Diag;

/// 实体的 data_scope 用：「这张表本身」的作用域（refgen 生成 `refs.note_self: Note(chain.self_scope, "", false)`）
pub const self_scope = orm.self_scope;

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

/// table 的白名单：`.all` 是结果里所有标量字段（键是字段名，表达式是 select 里的那一项），结构体是自己列的键 → 列或表达式，
/// void 是都不允许。值的类型用来解析请求里的文字
fn tableColumns(comptime E: type, comptime R: type, comptime columns: ?[]const orm.Column, comptime S: type) []const dynamic.Column {
    var out: []const dynamic.Column = &.{};
    if (S == void) return out;
    if (S == @EnumLiteral()) {
        if (columns) |cols| {
            for (cols) |c| if (std.mem.find(u8, c.as, "__") == null) {
                out = out ++ &[_]dynamic.Column{.{ .name = c.as, .e = c.e, .T = @FieldType(R, c.as) }};
            };
        } else for (@typeInfo(E).@"struct".field_names) |f| {
            out = out ++ &[_]dynamic.Column{.{ .name = f, .e = orm.col("", "", f), .T = @FieldType(E, f) }};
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

/// 查询的开关：关掉的过滤条件（without）、FOR UPDATE（forUpdate）、动态排序的候选（sortBy 的 keys 的类型，void 是没有）、
/// 每组前 n 条（perGroup 的参数类型，void 是没有）、递归取下级 / 上级（descendantsOf / ancestorsOf）
const QueryOpts = struct { filters: orm.Filters = .{}, lock: bool = false, sort: type = void, group: type = void, tree: TreeDir = .none, tree_self: bool = false };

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
            // 嵌套对象的列（company__name）、可空对象的标记（__n_）不算
            for (cols) |c| if (std.mem.find(u8, c.as, "__") == null) {
                names = names ++ &[_][]const u8{c.as};
                exprs = exprs ++ &[_]orm.Expr{.{ .lit = c.as }};
            };
        } else for (@typeInfo(E).@"struct".field_names) |f| {
            names = names ++ &[_][]const u8{f};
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
    if (names.len > sql.max_sort_choices) @compileError("sortBy takes at most 126 candidates");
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
        /// sortBy 选中的键（sql.sortCode 打包）
        sort: ?i64 = null,
        /// perGroup 的参数
        grp: Group = if (opts.group == void) {} else undefined,
        /// descendantsOf / ancestorsOf 的起点和深度
        tree_args: TreeField = if (opts.tree == .none) {} else undefined,

        const Self = @This();
        const Group = if (opts.group == void) void else opts.group;
        const TreeField = if (opts.tree == .none) void else TreeArgs(E);
        pub const Row = R;

        /// 主查询和 count / exists 共用的部分，按同样的顺序降：参数序号一致（table 用主查询的参数值执行 count 的模板）
        fn lowerCommon(comptime lw: *orm.Lower, comptime spec: *orm.SelectSpec) void {
            spec.joins = lowerJoins(J, &.{"j"}, lw);
            spec.where = lowerAll(W, &.{"w"}, lw);
            if (opts.tree != .none) spec.tree = .{
                .dir = if (opts.tree == .descendants) .descendants else .ancestors,
                .key = keyOf(E)[0],
                .parent = treeParent(E),
                .start = lw.param(&.{ "tree_args", "start" }),
                .max_depth = lw.param(&.{ "tree_args", "max_depth" }),
                .self = opts.tree_self,
            };
            if (opts.group != void) spec.per_group = .{
                .partition = lowerOperands(opts.group.Part, &.{ "grp", "p" }, lw),
                .order = lowerOrder(opts.group.Ord, &.{ "grp", "o" }, lw),
                .limit = lw.param(&.{ "grp", "n" }),
            };
            spec.group_by = lowerOperands(G, &.{"g"}, lw);
            spec.having = lowerAll(H, &.{"h"}, lw);
        }

        const plan: Plan = blk: {
            var lw: orm.Lower = .{};
            var spec: orm.SelectSpec = .{ .table = orm.tableOf(E), .filters = opts.filters, .lock = opts.lock };
            lowerCommon(&lw, &spec);
            spec.order_by = lowerOrder(O, &.{"o"}, &lw);
            var includes: []const IncludeInfo = &.{};
            if (M != void) {
                const shape = lowerDto(R, M, E, "", "", "", &.{"m"}, leftScopes(spec.joins), &lw);
                checkGrouped(shape.columns, spec.group_by);
                spec.columns = shape.columns;
                includes = shape.includes;
            }
            spec.limit = optionalParam(&.{"lim"}, &lw);
            spec.offset = optionalParam(&.{"off"}, &lw);
            var sort_keys: []const []const u8 = &.{};
            if (opts.sort != void) {
                const cands = sortCandidates(E, opts.sort, if (M != void) spec.columns else null);
                spec.sorts = cands.exprs;
                spec.sort_param = lw.param(&.{"sort"}).param;
                sort_keys = cands.names;
            }
            break :blk .{ .spec = spec, .srcs = lw.srcs, .includes = includes, .sort_keys = sort_keys };
        };
        /// count() / exists()：同样的条件，不要排序、分页和 include
        const count_plan = scalarPlan(.count);
        const exists_plan = scalarPlan(.exists);

        /// 分组查询、perGroup 的 count 数里层查询的行数（`SELECT COUNT(*) FROM (…) t_g`）；exists 不管 perGroup（每组至少一条）
        fn scalarPlan(comptime kind: enum { count, exists }) Plan {
            var lw: orm.Lower = .{};
            var spec: orm.SelectSpec = .{ .table = orm.tableOf(E), .filters = opts.filters };
            lowerCommon(&lw, &spec);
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
            inline for (.{ "w", "o", "m", "g", "h", "j", "lim", "off", "sort", "grp", "tree_args" }) |f| {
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

        pub fn limit(self: Self, n: u32) Self {
            return self.rebuild(Self, .{ .lim = n });
        }

        pub fn offset(self: Self, n: u32) Self {
            return self.rebuild(Self, .{ .off = n });
        }

        /// 关掉实体声明的一个过滤条件：`.without(.soft_delete)` 软删除的行也查出来，`.without(.tenant)` 不按租户过滤。
        /// 根表、JOIN、子查询、toList 的第二条查询都不加
        pub fn without(self: Self, comptime f: orm.Filter) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.off(f) })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .filters = opts.filters.off(f) })), .{});
        }

        /// 按请求里的排序键排（`-amount,name` 或 `amount desc, name asc`），排在 orderBy 前面。
        /// keys：`.all` 是结果里所有标量字段（键就是字段名），或自己列出能排的键 `.{ .name = u.name, .hot = u.posts().count() }`。
        /// 候选在编译期规划好，运行期只挑；不认识的键是 error.InvalidRequest，原因（含能用的键）写进 diag
        pub fn sortBy(self: Self, text: []const u8, keys: anytype, diag: *sql.Diag) dynamic.Error!Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .sort = @TypeOf(keys) })) {
            if (@TypeOf(keys) == @EnumLiteral() and keys != .all) @compileError("sortBy keys: .all or a struct of columns, e.g. .{ .name = u.name }");
            const Q = Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .sort = @TypeOf(keys) }));
            var out = self.rebuild(Q, .{});
            out.sort = try dynamic.packSort(text, Q.plan.sort_keys, comptime dynamic.joinNames(Q.plan.sort_keys), diag);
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

        /// SELECT … FOR UPDATE OF 根表：锁住查到的行直到事务结束。只能在事务里执行（toList / first / find），count / exists 不锁
        pub fn forUpdate(self: Self) Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = true })) {
            return self.rebuild(Query(E, R, W, O, M, G, H, J, withOpts(opts, .{ .lock = true })), .{});
        }

        /// 只渲染主查询（测试、日志用）。target 是方言（`.postgres`），或执行器（带上它的上下文和过滤开关）
        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !sql.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 执行：主查询一条，每个 toList 再一条（按父键批量取，不是每行一条）。结果和字符串都在 arena 里。
        pub fn toList(self: Self, db: anytype, arena: std.mem.Allocator) ![]R {
            if (opts.lock and !comptime isTransaction(@TypeOf(db))) @compileError("forUpdate() locks rows until the transaction ends; run it on a transaction (db.begin())");
            return (try load(R, plan, opts.filters, self, self, db, arena)).items;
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
            const t = try sql.planSelect(arena, spec, env.d, diag);
            const st = try sql.render(arena, t, try runtimeValues(arena, &base, x.vals.items, t.ctx, ctx, diag));
            const rows = try db.query(arena, st.sql, st.params);
            const items = (try assemble(R, plan, opts.filters, self, rows, db, arena)).items;

            // 总数：同样的条件（count 的参数序号和主查询的前几个一致：都是先降 join 再降 where）
            const total = request.total orelse blk: {
                var cs = count_plan.spec;
                cs.filters = comptime count_plan.spec.filters.both(env.filters);
                cs.params = spec.params;
                cs.where = try concat(arena, orm.Expr, cs.where, x.where.items);
                const ct = try sql.planSelect(arena, cs, env.d, diag);
                const cst = try sql.render(arena, ct, try runtimeValues(arena, &base, x.vals.items, ct.ctx, ctx, diag));
                break :blk try orm.fromValue(i64, arena, (try db.query(arena, cst.sql, cst.params))[0][0]);
            };
            return .{ .rows = items, .total = total, .page = request.page, .size = request.page_size };
        }

        /// 第 page 页（从 1 起），每页 size 行，同时给出总行数
        pub fn toPage(self: Self, db: anytype, arena: std.mem.Allocator, page: u32, size: u32) !Page(R) {
            const total = try self.count(db, arena);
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
    const st = try renderTo(plan, db, args, arena);
    const n = try db.exec(arena, st.sql, st.params);
    if (plan.versioned and n == 0) return error.VersionConflict;
    try afterWrite(plan, db, arena, st, n, key);
    return n;
}

/// 带 RETURNING 的插入：取回返回的行，审计事件的主键是每行的第一列（id）
fn runWriteRows(comptime plan: WritePlan, args: anytype, db: anytype, arena: std.mem.Allocator) ![]const []const orm.Value {
    const st = try renderTo(plan, db, args, arena);
    const rows = try db.query(arena, st.sql, st.params);
    if (@hasDecl(CtxOf(@TypeOf(db)), "onWrite")) {
        const key = try arena.alloc(orm.Value, if (plan.spec.returning.len > 0) rows.len else 0);
        for (key, rows) |*k, row| k.* = row[0];
        try afterWrite(plan, db, arena, st, rows.len, key);
    }
    return rows;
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
    /// 这次写入用的 arena（事件里的字符串在它里面，钩子里的写入也用它）
    arena: std.mem.Allocator,

    pub const Kind = enum { insert, update, delete, soft_delete };
};

fn afterWrite(comptime plan: WritePlan, db: anytype, arena: std.mem.Allocator, st: sql.Statement, affected: u64, key: []const orm.Value) !void {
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
        const key_at = comptime indexOf(columns, inc.key_as);
        var keys: std.ArrayList(orm.Value) = .empty;
        for (rows) |row| if (!contains(keys.items, row[key_at])) try keys.append(arena, row[key_at]);
        const child = comptime childPlan(inc, filters);
        const Child = inc.Child;
        const loaded = try load(Child, child, filters, root, withKeys(root, keys.items), db, arena);
        const parent_at = comptime indexOf(child.template(envOf(@TypeOf(db))).columns, "__parent");
        for (rows, items) |row, *item| {
            if (inc.one) {
                // first：第二条查询已经每个父项只留一条
                @field(item, inc.field) = for (loaded.rows, loaded.items) |cr, c| {
                    if (std.meta.eql(cr[parent_at], row[key_at])) break c;
                } else null;
            } else {
                var list: std.ArrayList(Child) = .empty;
                for (loaded.rows, loaded.items) |cr, c| if (std.meta.eql(cr[parent_at], row[key_at])) try list.append(arena, c);
                @field(item, inc.field) = list.items;
            }
        }
    }
    return .{ .items = items, .rows = rows };
}

fn indexOf(comptime names: []const []const u8, comptime name: []const u8) usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    @compileError("no result column '" ++ name ++ "'");
}

fn contains(list: []const orm.Value, v: orm.Value) bool {
    for (list) |x| if (std.meta.eql(x, v)) return true;
    return false;
}

/// 一行 → 结果类型：一对多字段先空着（由 include 填），嵌套对象按 `prefix字段__` 的列拼，可空对象看 `__n_` 列是不是 NULL。
/// 结构体字段有同名的列时是一列（JSON 列、时刻、小数这类自己解码的类型），没有才是嵌套对象。
fn decode(comptime T: type, comptime columns: []const []const u8, comptime prefix: []const u8, comptime incs: []const IncludeInfo, row: []const orm.Value, arena: std.mem.Allocator) !T {
    var out: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, FT| {
        const Obj = if (@typeInfo(FT) == .optional) @typeInfo(FT).optional.child else FT;
        if (comptime isIncluded(incs, name)) {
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

/// 按主键写一行：`update(E).entity(row)` 改主键以外的列，`delete(E).entity(row)` 删这一行。
/// 更新不改库生成的列、租户列、on_insert 的列、软删除列；on_update 的列和版本列由规则写。
/// 有乐观锁时条件带上 `版本 = row 里的版本`，改 / 删到 0 行是 error.VersionConflict。
pub fn EntityWrite(comptime E: type, comptime kind: enum { update, delete }, comptime F: orm.Filters) type {
    return struct {
        row: E,
        const Self = @This();

        const plan: WritePlan = blk: {
            var lw: orm.Lower = .{};
            var set: []const orm.WriteSpec.Assign = &.{};
            if (kind == .update) {
                for (@typeInfo(E).@"struct".field_names) |f| {
                    if (orm.isKey(E, f) or orm.isGenerated(E, f) or insertFilled(E, f) or updateFilled(E, f) or isSoftDelete(E, f)) continue;
                    set = set ++ &[_]orm.WriteSpec.Assign{.{ .field = f, .e = lw.param(&.{ "row", f }) }};
                }
                if (set.len == 0) @compileError("update(" ++ @typeName(E) ++ ").entity: no column to update (all are primary key, generated or filled by rules)");
            }
            var where: []const orm.Expr = &.{};
            for (keyOf(E)) |f| where = where ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", f), lw.param(&.{ "row", f }))};
            const version = orm.tableOf(E).version;
            if (version) |v| where = where ++ &[_]orm.Expr{orm.cmp(.eq, orm.col("", "", v.name), lw.param(&.{ "row", v.name }))};
            break :blk .{
                .spec = .{ .kind = if (kind == .update) .update else .delete, .table = orm.tableOf(E), .set = set, .where = where, .filters = F },
                .srcs = lw.srcs,
                .entity = E,
                .versioned = version != null,
            };
        };

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !sql.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 返回改到 / 删掉的行数（0 是这个主键的行已经不在了；有乐观锁时是 error.VersionConflict）
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            const pk = comptime keyOf(E);
            var key: [pk.len]orm.Value = undefined;
            inline for (pk, 0..) |f, i| key[i] = try orm.types.encode(arena, @field(self.row, f));
            return runExec(plan, self, db, arena, &key);
        }
    };
}

/// `update(E).entities(rows)`：逐行按主键更新。每行一条语句，要么全成要么全不成时放在事务里（db.begin()）
pub fn EntitiesUpdate(comptime E: type, comptime F: orm.Filters) type {
    return struct {
        rows: []const E,

        /// 返回改到的总行数；有乐观锁时某一行改到 0 行就停在那里，返回 error.VersionConflict
        pub fn execute(self: @This(), db: anytype, arena: std.mem.Allocator) !u64 {
            var total: u64 = 0;
            for (self.rows) |row| total += try (EntityWrite(E, .update, F){ .row = row }).execute(db, arena);
            return total;
        }
    };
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
        _ = orm.columnName(E, f);
        const F = @FieldType(V, f);
        const s = deeper(src, &.{f});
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

pub fn insert(comptime E: type) Insert(E, struct {}, void, .{}) {
    return .{ .v = .{}, .c = {} };
}

/// V：values 给的值——一行（结构体，可以是整个实体）或多行（切片）；C：ON CONFLICT 子句（void 是没有）；F：关掉的过滤条件。
/// 规则填的列（租户、版本、on_insert）values 里没给就按规则填；传整个实体时总是按规则填。
pub fn Insert(comptime E: type, comptime V: type, comptime C: type, comptime F: orm.Filters) type {
    return struct {
        v: V,
        c: C,
        const Self = @This();
        /// 一行的类型；多行时是切片的元素类型
        const Row = RowOf(V);
        const batch = Row != V;

        /// 一行：`.{ .name = … }` 或整个实体（不写自增列）；多行：切片，写成一条 `VALUES (…), (…)`
        pub fn values(self: Self, v: anytype) Insert(E, @TypeOf(v), C, F) {
            return .{ .v = v, .c = self.c };
        }

        /// upsert：这几列（主键或唯一约束）冲突时，接 ignore() 什么都不做，或 merge(…) 用这次的值覆盖那几列
        pub fn onConflict(self: Self, keys: anytype) OnConflict(E, V, @TypeOf(keys), F) {
            return .{ .v = self.v, .keys = keys };
        }

        /// 关掉一个过滤条件：`.without(.tenant)` 租户列不从上下文填，values 里可以自己写
        pub fn without(self: Self, comptime f: orm.Filter) Insert(E, V, C, F.off(f)) {
            return .{ .v = self.v, .c = self.c };
        }

        /// 有 id 列时带 RETURNING id（returnId / returnIds 和 render 用）；execute 用不带的；returnEntity 返回整行
        const plan = writePlan(if (@hasField(E, "id")) &.{"id"} else &.{});
        const plain = writePlan(&.{});
        const whole = writePlan(@typeInfo(E).@"struct".field_names);

        fn writePlan(comptime returning: []const []const u8) WritePlan {
            var lw: orm.Lower = .{};
            const set = assigns(E, Row, &.{"v"}, &lw);
            if (set.len == 0) @compileError("insert(" ++ @typeName(E) ++ "): values(...) sets no columns");
            return .{ .spec = .{
                .kind = .insert,
                .table = orm.tableOf(E),
                .set = set,
                .conflict = if (C == void) null else C.spec(E, Row),
                .returning = returning,
                .batch = batch,
                .filters = F,
            }, .srcs = lw.srcs, .entity = E };
        }

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !sql.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 插入，返回插入的行数（upsert 的 ignore 撞上冲突时是 0；多行但切片是空的时不发语句，是 0）
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            if (batch and self.v.len == 0) return 0;
            return runExec(plain, self, db, arena, &.{});
        }

        /// 插入一行，返回新行的 id（PG 用 RETURNING）。没有插入（upsert 的 ignore 撞上冲突）是 error.NotInserted
        pub fn returnId(self: Self, db: anytype, arena: std.mem.Allocator) !i64 {
            if (batch) @compileError("returnId inserts one row; use returnIds for a slice of rows");
            requireReturning(E, @TypeOf(db), "returnId");
            const rows = try runWriteRows(plan, self, db, arena);
            if (rows.len == 0) return error.NotInserted;
            return orm.fromValue(i64, arena, rows[0][0]);
        }

        /// 插入多行，按顺序返回新行的 id（结果在 arena 里）。upsert 的 ignore 撞上冲突的行没有 id，结果会短一些
        pub fn returnIds(self: Self, db: anytype, arena: std.mem.Allocator) ![]i64 {
            if (!batch) @compileError("returnIds inserts a slice of rows; use returnId for one row");
            requireReturning(E, @TypeOf(db), "returnIds");
            if (self.v.len == 0) return &.{};
            const rows = try runWriteRows(plan, self, db, arena);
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

pub fn OnConflict(comptime E: type, comptime V: type, comptime K: type, comptime F: orm.Filters) type {
    return struct {
        v: V,
        keys: K,
        const Self = @This();

        /// ON CONFLICT (…) DO NOTHING
        pub fn ignore(self: Self) Insert(E, V, Upsert(K, void), F) {
            return .{ .v = self.v, .c = .{} };
        }

        /// ON CONFLICT (…) DO UPDATE SET 列 = EXCLUDED.列：这几列用这次要插入的值覆盖；`merge(.{})` 是插入的列除了冲突列都覆盖
        pub fn merge(self: Self, cols: anytype) Insert(E, V, Upsert(K, @TypeOf(cols)), F) {
            return .{ .v = self.v, .c = .{} };
        }
    };
}

/// 冲突列和要覆盖的列都在类型里（引用是零大小的，不占值）；U 是 void 时 DO NOTHING
fn Upsert(comptime K: type, comptime U: type) type {
    return struct {
        fn spec(comptime E: type, comptime V: type) orm.WriteSpec.Conflict {
            const keys = rootFields(E, K, "onConflict");
            if (keys.len == 0) @compileError("onConflict needs the conflicting columns, e.g. .{u.email}");
            if (U == void) return .{ .keys = keys, .update = null };
            // merge(.{})：这次插入的列除了冲突列都覆盖
            const merged = if (@typeInfo(U).@"struct".field_names.len == 0) mergeAll(E, V, keys) else rootFields(E, U, "merge");
            for (merged) |f| {
                if (!@hasField(V, f)) @compileError("merge: column '" ++ f ++ "' is not in values(...)");
                for (keys) |k| if (std.mem.eql(u8, k, f)) @compileError("merge: column '" ++ f ++ "' is the conflict key");
            }
            return .{ .keys = keys, .update = merged };
        }
    };
}

/// merge(.{}) 要覆盖的列：values 给的列（传整个实体时不含库生成的列）去掉冲突列
fn mergeAll(comptime E: type, comptime V: type, comptime keys: []const []const u8) []const []const u8 {
    const Row = RowOf(V);
    var out: []const []const u8 = &.{};
    for (@typeInfo(Row).@"struct".field_names) |f| {
        if (Row == E and orm.isGenerated(E, f)) continue;
        const is_key = for (keys) |k| {
            if (std.mem.eql(u8, k, f)) break true;
        } else false;
        if (!is_key) out = out ++ &[_][]const u8{f};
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
    return .{ .v = .{}, .w = .{} };
}

/// on_update 的列 set 里没给就按规则填，版本列加一；条件之外还有实体声明的过滤条件（不算作条件）
pub fn Update(comptime E: type, comptime V: type, comptime W: type, comptime F: orm.Filters) type {
    return struct {
        v: V,
        w: W,
        const Self = @This();

        pub fn set(self: Self, v: anytype) Update(E, @TypeOf(v), W, F) {
            return .{ .v = v, .w = self.w };
        }

        pub fn where(self: Self, conds: anytype) Update(E, V, struct { W, @TypeOf(conds) }, F) {
            return .{ .v = self.v, .w = .{ self.w, conds } };
        }

        /// 明确要改整张表（没有条件也没写 all() 是 error.UnconditionalWrite）；实体声明的过滤条件照样加
        pub fn all(self: Self) Update(E, V, struct { W, WholeTable }, F) {
            return .{ .v = self.v, .w = .{ self.w, WholeTable{} } };
        }

        /// 关掉一个过滤条件（`.without(.tenant)`、`.without(.soft_delete)`）
        pub fn without(self: Self, comptime f: orm.Filter) Update(E, V, W, F.off(f)) {
            return .{ .v = self.v, .w = self.w };
        }

        /// 按主键整行更新：改主键以外的列（库生成的列、租户列、on_insert 的列不改）；有乐观锁时带版本条件
        pub fn entity(_: Self, row: E) EntityWrite(E, .update, F) {
            return .{ .row = row };
        }

        /// 按主键逐行更新
        pub fn entities(_: Self, rows: []const E) EntitiesUpdate(E, F) {
            return .{ .rows = rows };
        }

        const plan: WritePlan = blk: {
            var lw: orm.Lower = .{};
            const set_ = assigns(E, V, &.{"v"}, &lw);
            const conds = lowerAll(W, &.{"w"}, &lw);
            break :blk .{ .spec = .{ .kind = .update, .table = orm.tableOf(E), .set = set_, .where = conds, .filters = F }, .srcs = lw.srcs, .entity = E };
        };

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !sql.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 更新，返回改到的行数；条件全被跳过时是 error.UnconditionalWrite，不发语句
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            return runExec(plan, self, db, arena, &.{});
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
    return .{ .w = .{} };
}

/// 有软删除列的实体：改写成把它设成当前时间的 UPDATE（已经删掉的行不再改），hardDelete() 才是物理删除
pub fn Delete(comptime E: type, comptime W: type, comptime F: orm.Filters) type {
    return struct {
        w: W,
        const Self = @This();

        pub fn where(self: Self, conds: anytype) Delete(E, struct { W, @TypeOf(conds) }, F) {
            return .{ .w = .{ self.w, conds } };
        }

        /// 明确要删整张表（没有条件也没写 all() 是 error.UnconditionalWrite）；软删除、租户等过滤条件照样加
        pub fn all(self: Self) Delete(E, struct { W, WholeTable }, F) {
            return .{ .w = .{ self.w, WholeTable{} } };
        }

        /// 物理删除（就是 `.without(.soft_delete)`）：不改写成 UPDATE，已经软删除的行也删
        pub fn hardDelete(self: Self) Delete(E, W, F.off(.soft_delete)) {
            return .{ .w = self.w };
        }

        /// 关掉一个过滤条件（`.without(.tenant)`）
        pub fn without(self: Self, comptime f: orm.Filter) Delete(E, W, F.off(f)) {
            return .{ .w = self.w };
        }

        /// 按主键删这一行；有乐观锁时带版本条件
        pub fn entity(_: Self, row: E) EntityWrite(E, .delete, F) {
            return .{ .row = row };
        }

        const plan: WritePlan = blk: {
            var lw: orm.Lower = .{};
            const conds = lowerAll(W, &.{"w"}, &lw);
            break :blk .{ .spec = .{ .kind = .delete, .table = orm.tableOf(E), .where = conds, .filters = F }, .srcs = lw.srcs, .entity = E };
        };

        pub fn render(self: Self, target: anytype, arena: std.mem.Allocator) !sql.Statement {
            return renderTo(plan, target, self, arena);
        }

        /// 删除，返回删掉的行数；条件全被跳过时是 error.UnconditionalWrite，不发语句
        pub fn execute(self: Self, db: anytype, arena: std.mem.Allocator) !u64 {
            return runExec(plan, self, db, arena, &.{});
        }
    };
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
    try expectSql(q, "SELECT t0.id AS id, t0.company_id AS __n_company, t1.name AS company__name, t1.city AS company__city" ++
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
        "SELECT t0.id AS id, t0.company_id AS __n_company, t1.city AS company__label FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id", &.{});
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
    var pg: testing.FakeDb = .{ .responses = &.{ &.{}, &.{&.{.{ .int = 7 }}} } };
    const page = try q.table(&pg, arena, req, allow, &diag);
    try std.testing.expectEqual(7, page.total);
    try std.testing.expectEqual(2, page.page);
    const conds = " WHERE t0.name <> $1 AND t0.company_id = ANY($2) AND t0.name LIKE '%' || $3 || '%' AND (t0.age >= $4 OR t0.age IS NULL)";
    try std.testing.expectEqualStrings("SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++ conds ++ " ORDER BY t0.age DESC, t0.id LIMIT $5 OFFSET $6", pg.sqls[0]);
    try std.testing.expectEqualDeep(&[_]orm.Value{
        .{ .text = "x" }, .{ .list = &.{ .{ .int = 1 }, .{ .int = 2 } } }, .{ .text = "a\\_b" }, .{ .int = 18 }, .{ .int = 5 }, .{ .int = 5 },
    }, pg.params[0]);
    try std.testing.expectEqualStrings("SELECT COUNT(*) AS v FROM t_user t0" ++ conds, pg.sqls[1]);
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
