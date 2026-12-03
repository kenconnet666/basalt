//! 前端 A：结构体字面量（同 Prisma / jetquery）。条件、排序都是匿名结构体，字段名就是列名或关系名：
//!
//!     literal.select(User, .{
//!         .where = .{
//!             .name = .{ .like = "ts%" },
//!             .age = .{ .ge = literal.opt(min_age) },        // min_age 为 null 就不加这一条
//!             .company = .{ .city = "Hangzhou" },              // 多对一：隐式 LEFT JOIN
//!             .posts = .{ .any = .{ .score = .{ .gt = 10 } } }, // 一对多：EXISTS
//!         },
//!         .order_by = .{ .created_at = .desc },
//!         .limit = 20,
//!     })
//!
//! 字段的值是普通值时是相等，是结构体时是运算（eq ne lt le gt ge like starts_with in）；`null` 是 IS NULL。
//! `.@"or" = .{ .{...}, .{...} }`、`.not = .{...}` 组合。类型、列名、关系名写错都是编译错误。

const std = @import("std");
const orm = @import("orm.zig");

/// 可选的运算数：值为 null 时整条条件跳过（搜索表单里没填的项）。
pub fn opt(v: anytype) Opt(@TypeOf(v)) {
    return .{ .value = v };
}

pub fn Opt(comptime T: type) type {
    return struct {
        value: T,
        pub const is_opt = true;
    };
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

pub fn spec(comptime E: type, comptime Args: type) orm.SelectSpec {
    var l: orm.Lower = .{};
    var s: orm.SelectSpec = .{ .Entity = E };
    if (@hasField(Args, "where")) s.where = filter(E, "", "", @FieldType(Args, "where"), &.{"where"}, &l);
    if (@hasField(Args, "order_by")) s.order_by = order(E, "", @FieldType(Args, "order_by"));
    if (@hasField(Args, "limit")) s.limit = l.param(&.{"limit"});
    s.srcs = l.srcs;
    return s;
}

/// 一个筛选结构体 → 一组 AND 条件。`E` 是作用域的根实体，`path` 是作用域里的多对一路径。
pub fn filter(
    comptime E: type,
    comptime scope: []const u8,
    comptime path: []const u8,
    comptime F: type,
    comptime src: []const []const u8,
    comptime l: *orm.Lower,
) []const orm.Expr {
    const PE = orm.EntityAt(E, path);
    var out: []const orm.Expr = &.{};
    for (@typeInfo(F).@"struct".field_names) |name| {
        const V = @FieldType(F, name);
        const s = src ++ &[_][]const u8{name};
        if (std.mem.eql(u8, name, "or")) {
            var alts: []const orm.Expr = &.{};
            for (@typeInfo(V).@"struct".field_names) |i| {
                alts = alts ++ &[_]orm.Expr{orm.allOf(filter(E, scope, path, @FieldType(V, i), s ++ &[_][]const u8{i}, l))};
            }
            out = out ++ &[_]orm.Expr{.{ .any = alts }};
        } else if (std.mem.eql(u8, name, "not")) {
            out = out ++ &[_]orm.Expr{.{ .not = orm.box(orm.Expr, orm.allOf(filter(E, scope, path, V, s, l))) }};
        } else if (orm.relationOf(PE, name)) |rel| {
            out = out ++ switch (rel.kind) {
                .one => filter(E, scope, orm.joinPath(path, name), V, s, l),
                .many => many(rel.Target, scope, path, name, V, s, l),
            };
        } else {
            out = out ++ column(PE, scope, path, name, V, s, l);
        }
    }
    return out;
}

/// 一对多：`.posts = .{ .any = 筛选 }`、`.none = 筛选`、`.count = .{ .gt = 3 }`。
fn many(
    comptime Target: type,
    comptime scope: []const u8,
    comptime path: []const u8,
    comptime name: []const u8,
    comptime V: type,
    comptime src: []const []const u8,
    comptime l: *orm.Lower,
) []const orm.Expr {
    const inner = scope ++ "/" ++ orm.joinPath(path, name);
    var out: []const orm.Expr = &.{};
    for (@typeInfo(V).@"struct".field_names) |op| {
        const s = src ++ &[_][]const u8{op};
        const sub: orm.Sub = .{ .scope = inner, .outer_scope = scope, .outer_path = path, .relation = name };
        if (std.mem.eql(u8, op, "any") or std.mem.eql(u8, op, "none")) {
            var x = sub;
            x.cond = filter(Target, inner, "", @FieldType(V, op), s, l);
            out = out ++ &[_]orm.Expr{.{ .exists = .{ .sub = orm.box(orm.Sub, x), .negated = op[0] == 'n' } }};
        } else if (std.mem.eql(u8, op, "count")) {
            out = out ++ ops(.{ .count = orm.box(orm.Sub, sub) }, i64, @FieldType(V, op), s, l, name ++ ".count");
        } else @compileError("to-many relation '" ++ name ++ "' supports any / none / count, got '" ++ op ++ "'");
    }
    return out;
}

fn column(
    comptime PE: type,
    comptime scope: []const u8,
    comptime path: []const u8,
    comptime name: []const u8,
    comptime V: type,
    comptime src: []const []const u8,
    comptime l: *orm.Lower,
) []const orm.Expr {
    _ = orm.columnName(PE, name);
    const ColT = @FieldType(PE, name);
    const c = orm.col(scope, path, name);
    const what = @typeName(PE) ++ "." ++ name;
    const is_ops = @typeInfo(V) == .@"struct" and !@typeInfo(V).@"struct".is_tuple and !@hasDecl(V, "is_opt");
    if (is_ops) return ops(c, ColT, V, src, l, what);
    return &.{operand(.eq, c, ColT, V, src, l, what)};
}

/// `.{ .ge = 1, .lt = 10 }` → 两条比较。
fn ops(
    comptime lhs: orm.Expr,
    comptime ColT: type,
    comptime V: type,
    comptime src: []const []const u8,
    comptime l: *orm.Lower,
    comptime what: []const u8,
) []const orm.Expr {
    var out: []const orm.Expr = &.{};
    for (@typeInfo(V).@"struct".field_names) |op_name| {
        const W = @FieldType(V, op_name);
        const s = src ++ &[_][]const u8{op_name};
        if (std.mem.eql(u8, op_name, "in")) {
            var items: []const orm.Expr = &.{};
            for (@typeInfo(W).@"struct".field_names) |i| {
                orm.checkOperand(ColT, @FieldType(W, i), what ++ " in");
                items = items ++ &[_]orm.Expr{l.param(s ++ &[_][]const u8{i})};
            }
            out = out ++ &[_]orm.Expr{.{ .in_list = .{ .e = orm.box(orm.Expr, lhs), .items = items } }};
        } else {
            const op = std.meta.stringToEnum(orm.CmpOp, op_name) orelse
                @compileError(what ++ ": unknown operator '" ++ op_name ++ "' (eq ne lt le gt ge like starts_with in)");
            out = out ++ &[_]orm.Expr{operand(op, lhs, ColT, W, s, l, what)};
        }
    }
    return out;
}

/// 一条比较；值是 `null` 时变成 IS [NOT] NULL，是 `opt(x)` 时变成可选条件。
fn operand(
    comptime op: orm.CmpOp,
    comptime lhs: orm.Expr,
    comptime ColT: type,
    comptime W: type,
    comptime src: []const []const u8,
    comptime l: *orm.Lower,
    comptime what: []const u8,
) orm.Expr {
    if (W == @TypeOf(null)) {
        if (op != .eq and op != .ne) @compileError(what ++ ": null can only be used with eq / ne");
        return .{ .is_null = .{ .e = orm.box(orm.Expr, lhs), .negated = op == .ne } };
    }
    const optional = @typeInfo(W) == .@"struct" and @hasDecl(W, "is_opt");
    const V = if (optional) @FieldType(W, "value") else W;
    if (op == .like or op == .starts_with) orm.checkText(ColT, what) else orm.checkOperand(ColT, V, what);
    const p = l.param(if (optional) src ++ &[_][]const u8{"value"} else src);
    const e = orm.cmp(op, lhs, p);
    return if (optional) .{ .optional = .{ .when = .{ .param = p.param }, .e = orm.box(orm.Expr, e) } } else e;
}

/// `.{ .created_at = .desc, .company = .{ .name = .asc } }`。方向是枚举字面量（编译期字段），从字段的默认值里读。
pub fn order(comptime E: type, comptime path: []const u8, comptime F: type) []const orm.Order {
    const PE = orm.EntityAt(E, path);
    const info = @typeInfo(F).@"struct";
    var out: []const orm.Order = &.{};
    for (info.field_names, info.field_types, info.field_attrs) |name, T, attrs| {
        if (orm.relationOf(PE, name) != null) {
            out = out ++ order(E, orm.joinPath(path, name), T);
        } else {
            _ = orm.columnName(PE, name);
            const dir = attrs.defaultValue(T) orelse @compileError("order_by." ++ name ++ " must be .asc or .desc");
            out = out ++ &[_]orm.Order{.{ .e = orm.col("", path, name), .desc = dir == .desc }};
        }
    }
    return out;
}

const schema = @import("schema.zig");
const User = schema.User;
const Company = schema.Company;
const expectSql = orm.expectSql;

test "字面量：普通条件、排序、分页，没有可选条件时 SQL 是编译期常量" {
    const limit: u32 = 20;
    const q = select(User, .{
        .where = .{ .name = .{ .like = "ts%" }, .age = .{ .ge = 18, .lt = 60 } },
        .order_by = .{ .created_at = .desc, .id = .asc },
        .limit = limit,
    });
    const sql = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " WHERE t0.name LIKE $1 AND t0.age >= $2 AND t0.age < $3 ORDER BY t0.created_at DESC, t0.id LIMIT $4";
    try std.testing.expectEqualStrings(sql, @TypeOf(q).sql_const.?);
    try expectSql(q, sql, &.{ .{ .text = "ts%" }, .{ .int = 18 }, .{ .int = 60 }, .{ .int = 20 } });
}

test "字面量：多对一隐式 join、一对多 EXISTS / COUNT、OR 和 IS NULL" {
    const q = select(User, .{ .where = .{
        .company = .{ .city = "Hangzhou", .name = .{ .starts_with = "Acme" } },
        .posts = .{ .any = .{ .score = .{ .gt = 10 }, .comments = .{ .any = .{ .body = .{ .like = "%orm%" } } } } },
        .@"or" = .{ .{ .age = null }, .{ .age = .{ .lt = 18 }, .company_id = .{ .ne = null } } },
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

test "字面量：可选条件在运行期决定留不留，参数重新编号" {
    const Form = struct { name: ?[]const u8, min_age: ?i32 };
    const forms = [_]Form{ .{ .name = null, .min_age = 30 }, .{ .name = "li", .min_age = null } };
    const expected = [_][]const u8{
        "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0 WHERE t0.age >= $1 AND t0.company_id IS NOT NULL",
        "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0 WHERE t0.name = $1 AND t0.company_id IS NOT NULL",
    };
    const params = [_][]const orm.Value{ &.{.{ .int = 30 }}, &.{.{ .text = "li" }} };
    for (forms, expected, params) |f, sql, p| {
        const q = select(User, .{ .where = .{
            .name = opt(f.name),
            .age = .{ .ge = opt(f.min_age) },
            .company_id = .{ .ne = null },
        } });
        try std.testing.expect(@TypeOf(q).sql_const == null);
        try expectSql(q, sql, p);
    }
}

test "字面量：参数里有编译期数字、外层是运行期结构体" {
    var min_age: ?i32 = 30;
    _ = &min_age;
    const q = select(User, .{ .where = .{ .age = .{ .ge = opt(min_age) }, .posts = .{ .any = .{ .score = .{ .gt = 10 } } } } });
    try expectSql(q, "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " WHERE t0.age >= $1 AND EXISTS (SELECT 1 FROM t_post t1 WHERE t1.user_id = t0.id AND t1.score > $2)", &.{ .{ .int = 30 }, .{ .int = 10 } });
}

test "字面量：反方向导航和多层多对一路径、IN、NOT、按关联列排序" {
    const q = select(schema.Comment, .{
        .where = .{
            .post = .{ .user = .{ .company = .{ .city = .{ .in = .{ "Hangzhou", "Shanghai" } } } } },
            .not = .{ .body = "spam" },
        },
        .order_by = .{ .post = .{ .user = .{ .name = .asc } } },
    });
    _ = Company;
    try expectSql(q, "SELECT t0.id, t0.post_id, t0.content FROM t_comment t0" ++
        " LEFT JOIN t_post t1 ON t1.id = t0.post_id LEFT JOIN t_user t2 ON t2.id = t1.user_id" ++
        " LEFT JOIN t_company t3 ON t3.id = t2.company_id" ++
        " WHERE t3.city IN ($1, $2) AND NOT (t0.content = $3) ORDER BY t2.name", &.{
        .{ .text = "Hangzhou" }, .{ .text = "Shanghai" }, .{ .text = "spam" },
    });
}
