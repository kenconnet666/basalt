//! 前端 B：列代理（同 easy-query / drizzle / diesel）。Zig 没有 lambda，表的代理是一个零大小的值，
//! 列、导航都从它开始；表达式的「结构」在类型里（同 diesel），值里只有参数：
//!
//!     const u = proxy.ref(User);
//!     const p = u.many(.posts).ref();             // 子查询里的表（代替 easy-query 的 p -> …）
//!     proxy.select(User, .{
//!         .where = .{
//!             u.c.name.like("ts%"),                    // u.c 是按列生成的字段（@Struct）
//!             u.one(.company).c.city.eq("Hangzhou"),   // 多对一：隐式 LEFT JOIN
//!             u.many(.posts).any(.{ p.c.score.gt(10) }),
//!             proxy.or_(.{ u.c.age.isNull(), u.c.age.lt(18) }),
//!         },
//!         .order_by = .{ u.c.created_at.desc() },
//!     })
//!
//! 整个条件的结构编译期已知，所以和字面量前端一样能在编译期得到整条 SQL。

const std = @import("std");
const orm = @import("orm.zig");

pub const opt = @import("literal.zig").opt;

pub fn ref(comptime E: type) Ref(E, "", "") {
    return .{};
}

/// 一张表（作用域 + 多对一路径）的代理。`Owner` 是路径尽头的实体。
pub fn Ref(comptime Owner: type, comptime scope: []const u8, comptime path: []const u8) type {
    return struct {
        /// 按列生成的字段：`u.c.name`
        c: Columns(Owner, scope, path) = .{},

        const Self = @This();

        /// 同 `u.c.name`，写法是 `u.col(.name)`（列名来自变量时也能用 `@field`）
        pub fn col(_: Self, comptime name: @EnumLiteral()) Col(scope, path, @tagName(name), @FieldType(Owner, @tagName(name))) {
            _ = orm.columnName(Owner, @tagName(name));
            return .{};
        }

        pub fn one(_: Self, comptime name: @EnumLiteral()) Ref(Rel(Owner, @tagName(name), .one).Target, scope, orm.joinPath(path, @tagName(name))) {
            return .{};
        }

        pub fn many(_: Self, comptime name: @EnumLiteral()) Many(Rel(Owner, @tagName(name), .many).Target, scope, path, @tagName(name)) {
            return .{};
        }
    };
}

fn Rel(comptime Owner: type, comptime name: []const u8, comptime kind: orm.RelKind) orm.Relation {
    const rel = orm.relationOf(Owner, name) orelse @compileError(@typeName(Owner) ++ " has no relation '" ++ name ++ "'");
    if (rel.kind != kind) @compileError("'" ++ name ++ "' is a to-" ++ @tagName(rel.kind) ++ " relation; use ." ++ @tagName(rel.kind) ++ "()");
    return rel;
}

/// 每列一个零大小的字段（带默认值），类型是这一列的 `Col`。
fn Columns(comptime Owner: type, comptime scope: []const u8, comptime path: []const u8) type {
    const info = @typeInfo(Owner).@"struct";
    var types: [info.field_names.len]type = undefined;
    var attrs: [info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (info.field_names, info.field_types, 0..) |name, T, i| {
        const C = Col(scope, path, name, T);
        types[i] = C;
        attrs[i] = .{ .default_value_ptr = &C{} };
    }
    return @Struct(.auto, null, info.field_names, &types, &attrs);
}

/// 一列。比较运算得到 `Cmp`，参数存在它的 `r` 里。
pub fn Col(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type) type {
    return struct {
        const Self = @This();
        pub const ColType = T;
        pub const what = path ++ "." ++ field;

        pub fn expr() orm.Expr {
            return orm.col(scope, path, field);
        }

        pub const eq = Ops(Self).eq;
        pub const ne = Ops(Self).ne;
        pub const lt = Ops(Self).lt;
        pub const le = Ops(Self).le;
        pub const gt = Ops(Self).gt;
        pub const ge = Ops(Self).ge;
        pub const like = Ops(Self).like;
        pub const startsWith = Ops(Self).startsWith;
        pub const isNull = Ops(Self).isNull;
        pub const isNotNull = Ops(Self).isNotNull;
        pub const asc = Ops(Self).asc;
        pub const desc = Ops(Self).desc;
    };
}

/// 列和聚合共用的运算（Zig 没有 mixin，用「声明 = 函数」把它们挂到各自的类型上，方法调用照样可用）。
fn Ops(comptime L: type) type {
    return struct {
        pub fn eq(_: L, v: anytype) Cmp(.eq, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn ne(_: L, v: anytype) Cmp(.ne, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn lt(_: L, v: anytype) Cmp(.lt, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn le(_: L, v: anytype) Cmp(.le, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn gt(_: L, v: anytype) Cmp(.gt, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn ge(_: L, v: anytype) Cmp(.ge, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn like(_: L, v: anytype) Cmp(.like, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn startsWith(_: L, v: anytype) Cmp(.starts_with, L, Norm(@TypeOf(v))) {
            return .{ .r = v };
        }
        pub fn isNull(_: L) Cmp(.eq, L, @TypeOf(null)) {
            return .{ .r = null };
        }
        pub fn isNotNull(_: L) Cmp(.ne, L, @TypeOf(null)) {
            return .{ .r = null };
        }
        pub fn asc(_: L) OrderItem(L, false) {
            return .{};
        }
        pub fn desc(_: L) OrderItem(L, true) {
            return .{};
        }
    };
}

/// 字面量数字是编译期类型，存进表达式的字段前先定成运行期类型。
fn Norm(comptime T: type) type {
    return switch (T) {
        comptime_int => i64,
        comptime_float => f64,
        else => T,
    };
}

fn isOperand(comptime R: type) bool {
    return @typeInfo(R) == .@"struct" and @hasDecl(R, "ColType");
}

pub fn Cmp(comptime op: orm.CmpOp, comptime L: type, comptime R: type) type {
    return struct {
        r: R,

        pub fn lower(comptime src: []const []const u8, comptime l: *orm.Lower) orm.Expr {
            const lhs = L.expr();
            if (R == @TypeOf(null)) return .{ .is_null = .{ .e = orm.box(orm.Expr, lhs), .negated = op == .ne } };
            // 列和列比较（也可以是子查询里引用外层的列）
            if (isOperand(R)) {
                orm.checkOperand(L.ColType, R.ColType, L.what);
                return orm.cmp(op, lhs, R.expr());
            }
            const optional = @typeInfo(R) == .@"struct" and @hasDecl(R, "is_opt");
            const V = if (optional) @FieldType(R, "value") else R;
            if (op == .like or op == .starts_with) orm.checkText(L.ColType, L.what) else orm.checkOperand(L.ColType, V, L.what);
            const p = l.param(src ++ (if (optional) &[_][]const u8{ "r", "value" } else &[_][]const u8{"r"}));
            const e = orm.cmp(op, lhs, p);
            return if (optional) .{ .optional = .{ .when = .{ .param = p.param }, .e = orm.box(orm.Expr, e) } } else e;
        }
    };
}

pub fn OrderItem(comptime L: type, comptime is_desc: bool) type {
    return struct {
        pub const order: orm.Order = .{ .e = L.expr(), .desc = is_desc };
    };
}

/// 一对多导航。
pub fn Many(comptime Target: type, comptime scope: []const u8, comptime path: []const u8, comptime name: []const u8) type {
    return struct {
        const Self = @This();
        pub const inner = scope ++ "/" ++ orm.joinPath(path, name);
        pub const sub: orm.Sub = .{ .scope = inner, .outer_scope = scope, .outer_path = path, .relation = name };

        /// 子查询里的表
        pub fn ref(_: Self) Ref(Target, inner, "") {
            return .{};
        }

        pub fn any(_: Self, conds: anytype) Exists(Self, @TypeOf(conds), false) {
            return .{ .conds = conds };
        }

        pub fn none(_: Self, conds: anytype) Exists(Self, @TypeOf(conds), true) {
            return .{ .conds = conds };
        }

        pub fn count(_: Self) Count(Self) {
            return .{};
        }
    };
}

pub fn Exists(comptime M: type, comptime C: type, comptime negated: bool) type {
    return struct {
        conds: C,

        pub fn lower(comptime src: []const []const u8, comptime l: *orm.Lower) orm.Expr {
            var s = M.sub;
            s.cond = lowerAll(C, src ++ &[_][]const u8{"conds"}, l);
            return .{ .exists = .{ .sub = orm.box(orm.Sub, s), .negated = negated } };
        }
    };
}

/// `u.many(.posts).count()`：可以比较、排序。
pub fn Count(comptime M: type) type {
    return struct {
        const Self = @This();
        pub const ColType = i64;
        pub const what = M.inner ++ ".count()";

        pub fn expr() orm.Expr {
            return .{ .count = orm.box(orm.Sub, M.sub) };
        }

        pub const eq = Ops(Self).eq;
        pub const gt = Ops(Self).gt;
        pub const ge = Ops(Self).ge;
        pub const lt = Ops(Self).lt;
        pub const asc = Ops(Self).asc;
        pub const desc = Ops(Self).desc;
    };
}

/// `or_(.{ a, b })`；元素是元组时表示一组 AND。
pub fn or_(items: anytype) Or(@TypeOf(items)) {
    return .{ .items = items };
}

pub fn Or(comptime T: type) type {
    return struct {
        items: T,

        pub fn lower(comptime src: []const []const u8, comptime l: *orm.Lower) orm.Expr {
            var alts: []const orm.Expr = &.{};
            for (@typeInfo(T).@"struct".field_names) |i| {
                alts = alts ++ &[_]orm.Expr{lowerOne(@FieldType(T, i), src ++ &[_][]const u8{ "items", i }, l)};
            }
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

        pub fn lower(comptime src: []const []const u8, comptime l: *orm.Lower) orm.Expr {
            return .{ .not = orm.box(orm.Expr, lowerOne(X, src ++ &[_][]const u8{"x"}, l)) };
        }
    };
}

fn lowerOne(comptime X: type, comptime src: []const []const u8, comptime l: *orm.Lower) orm.Expr {
    if (@typeInfo(X) == .@"struct" and @typeInfo(X).@"struct".is_tuple) return orm.allOf(lowerAll(X, src, l));
    if (!@hasDecl(X, "lower")) @compileError(@typeName(X) ++ " is not a condition");
    return X.lower(src, l);
}

fn lowerAll(comptime T: type, comptime src: []const []const u8, comptime l: *orm.Lower) []const orm.Expr {
    var out: []const orm.Expr = &.{};
    for (@typeInfo(T).@"struct".field_names) |i| out = out ++ &[_]orm.Expr{lowerOne(@FieldType(T, i), src ++ &[_][]const u8{i}, l)};
    return out;
}

pub fn select(comptime E: type, args: anytype) Query(E, @TypeOf(args)) {
    return .{ .args = args };
}

pub fn Query(comptime E: type, comptime Args: type) type {
    return struct {
        args: Args,

        pub const template = orm.compile(spec(E, Args));
        pub const sql_const = orm.constant(template);

        pub fn render(self: @This(), w: *std.Io.Writer, params: []orm.Value) !usize {
            return orm.render(template, self.args, w, params);
        }
    };
}

fn spec(comptime E: type, comptime Args: type) orm.SelectSpec {
    var l: orm.Lower = .{};
    var s: orm.SelectSpec = .{ .Entity = E };
    if (@hasField(Args, "where")) s.where = lowerAll(@FieldType(Args, "where"), &.{"where"}, &l);
    if (@hasField(Args, "order_by")) {
        const O = @FieldType(Args, "order_by");
        for (@typeInfo(O).@"struct".field_names) |i| s.order_by = s.order_by ++ &[_]orm.Order{@FieldType(O, i).order};
    }
    if (@hasField(Args, "limit")) s.limit = l.param(&.{"limit"});
    s.srcs = l.srcs;
    return s;
}

const schema = @import("schema.zig");
const User = schema.User;
const expectSql = orm.expectSql;

test "代理：和字面量前端同一条查询，得到同一句 SQL" {
    const u = ref(User);
    const p = u.many(.posts).ref();
    const cm = p.many(.comments).ref();
    const q = select(User, .{ .where = .{
        u.one(.company).c.city.eq("Hangzhou"),
        u.one(.company).c.name.startsWith("Acme"),
        u.many(.posts).any(.{ p.c.score.gt(10), p.many(.comments).any(.{cm.c.body.like("%orm%")}) }),
        or_(.{ u.c.age.isNull(), .{ u.c.age.lt(18), u.c.company_id.isNotNull() } }),
    } });
    try expectSql(q, "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE t1.city = $1 AND t1.name LIKE $2 || '%'" ++
        " AND EXISTS (SELECT 1 FROM t_post t2 WHERE t2.user_id = t0.id AND t2.score > $3" ++
        " AND EXISTS (SELECT 1 FROM t_comment t3 WHERE t3.post_id = t2.id AND t3.content LIKE $4))" ++
        " AND (t0.age IS NULL OR (t0.age < $5 AND t0.company_id IS NOT NULL))", &.{
        .{ .text = "Hangzhou" }, .{ .text = "Acme" }, .{ .int = 10 }, .{ .text = "%orm%" }, .{ .int = 18 },
    });
}

test "代理：列和列比较、子查询引用外层列、按聚合排序、可选条件" {
    const u = ref(User);
    const p = u.many(.posts).ref();
    const min_age: ?i32 = null;
    const q = select(User, .{
        .where = .{
            u.c.age.ge(opt(min_age)),
            u.many(.posts).none(.{p.c.score.lt(u.c.age)}),
            u.many(.posts).count().ge(3),
        },
        .order_by = .{ u.many(.posts).count().desc(), u.col(.id).asc() },
        .limit = @as(u32, 10),
    });
    try expectSql(q, "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " WHERE NOT EXISTS (SELECT 1 FROM t_post t1 WHERE t1.user_id = t0.id AND t1.score < t0.age)" ++
        " AND (SELECT COUNT(*) FROM t_post t2 WHERE t2.user_id = t0.id) >= $1" ++
        " ORDER BY (SELECT COUNT(*) FROM t_post t3 WHERE t3.user_id = t0.id) DESC, t0.id LIMIT $2", &.{ .{ .int = 3 }, .{ .int = 10 } });
}
