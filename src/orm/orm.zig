//! ORM 的共用词汇：实体声明、元数据、值和 IR。
//!
//! 分工：
//! - 前端（chain.zig）在编译期做类型检查，把写法降成这里的 IR（`Expr`、`SelectSpec`、`WriteSpec`），
//!   参数只记「从调用方的值里怎么取」（`Src`）。
//! - 规划和渲染（sql.zig）只看 IR 和元数据（`Table`），都是不含 `type` 的普通数据：
//!   同一个规划器在编译期跑就是常量 SQL，在运行期跑就是动态查询。

const std = @import("std");

/// 列类型（时间、日期、定点小数、JSON、枚举）和编解码的约定，见 types.zig
pub const types = @import("types.zig");
pub const DateTime = types.DateTime;
pub const Date = types.Date;
pub const Decimal = types.Decimal;

// ───────── 实体声明 ─────────

pub const RelKind = enum { one, many };

/// 关系：本实体的 `from` 列 = 目标实体的 `to` 列（字段名）。
/// 多对多（kind 是 many，Through 不是 void）：本实体.from = 中间表.through_from，中间表.through_to = 目标.to。
pub const Relation = struct {
    kind: RelKind,
    Target: type,
    from: []const u8,
    to: []const u8,
    Through: type = void,
    through_from: []const u8 = "",
    through_to: []const u8 = "",
};

/// 多对一 / 一对一：本实体的 from 列引用目标的 to 列。
pub fn one(comptime Target: type, comptime from: @EnumLiteral(), comptime to: @EnumLiteral()) Relation {
    return .{ .kind = .one, .Target = Target, .from = @tagName(from), .to = @tagName(to) };
}

/// 一对多：目标的 to 列引用本实体的 from 列。
pub fn many(comptime Target: type, comptime from: @EnumLiteral(), comptime to: @EnumLiteral()) Relation {
    return .{ .kind = .many, .Target = Target, .from = @tagName(from), .to = @tagName(to) };
}

/// 多对多：`orm.manyToMany(Role, .{ .through = UserRole, .from = .id, .through_from = .user_id, .through_to = .role_id, .to = .id })`。
/// 写法和一对多一样（any / count / toList），规划时多 JOIN 一次中间表。
pub fn manyToMany(comptime Target: type, comptime opts: anytype) Relation {
    return .{
        .kind = .many,
        .Target = Target,
        .from = @tagName(opts.from),
        .to = @tagName(opts.to),
        .Through = opts.through,
        .through_from = @tagName(opts.through_from),
        .through_to = @tagName(opts.through_to),
    };
}

/// 列引用里的这个路径指多对多的中间表（toList 的第二条查询按中间表的列取父键）
pub const through_path = "^";

/// 列名：默认就是字段名（Zig 字段本来就是 snake_case），`column_names` 里可以改。
pub fn columnName(comptime E: type, comptime field: []const u8) []const u8 {
    if (!@hasField(E, field)) @compileError(@typeName(E) ++ " has no column '" ++ field ++ "'");
    if (@hasDecl(E, "column_names") and @hasField(@TypeOf(E.column_names), field)) return @field(E.column_names, field);
    return field;
}

/// 主键（字段名）：`pub const primary_key = .id;`，复合主键写元组 `.{ .user_id, .role_id }`；没写时有 id 字段就是 id。
pub fn primaryKey(comptime E: type) []const []const u8 {
    comptime {
        if (!@hasDecl(E, "primary_key")) return if (@hasField(E, "id")) &.{"id"} else &.{};
        return fieldList(E, E.primary_key, "primary_key");
    }
}

/// 库生成的列（自增）：`pub const generated = .{.id};`；没写时只有一列的整数主键是自增的。
/// insert 传整个实体时不写这些列，按主键更新时也不改。
pub fn generatedFields(comptime E: type) []const []const u8 {
    comptime {
        if (@hasDecl(E, "generated")) return fieldList(E, E.generated, "generated");
        const pk = primaryKey(E);
        if (pk.len == 1 and @typeInfo(@FieldType(E, pk[0])) == .int) return pk;
        return &.{};
    }
}

pub fn isGenerated(comptime E: type, comptime field: []const u8) bool {
    return contains(generatedFields(E), field);
}

pub fn isKey(comptime E: type, comptime field: []const u8) bool {
    return contains(primaryKey(E), field);
}

// 用户 2026-12-03 定：规则写在实体上，运行期的值（当前租户、当前用户）来自执行器的上下文（`Scoped`）。
// 规划器按元数据处理它们，所有写法（根表、JOIN、子查询、第二条查询、增删改）都生效：
// - 租户 `pub const tenant = .tenant_id;`：读、改、删加 `tenant_id = 上下文里的 tenant_id`，insert 时从上下文填。
// - 乐观锁 `pub const optimistic_lock = .version;`（整数列）：insert 写 0，update 加一；按主键的写入带版本条件。
// - 写入时自动填 `pub const on_insert = .{ .created_at = orm.now, .created_by = orm.ctx(.user_id), .token = newToken };`，
//   `on_update` 同样写。values / set 里显式给了的列用给的值。函数是 `fn () T` 或 `fn (ctx: anytype) T`（ctx 是执行器的上下文）。

/// 写入时自动填的值。
pub const Fill = union(enum) {
    /// 库里的当前时间，Unix 毫秒（整数列；时间类型还没做）
    now,
    /// 规划器当成参数、渲染时由前端给值的名字：上下文的字段名，或实体上的函数（`@on_insert.字段`）
    ext: []const u8,
    /// 受信任的 SQL（版本的初值 0）
    sql: []const u8,
};

/// `on_insert` / `on_update` 里的当前时间
pub const now: Fill = .now;

/// `on_insert` / `on_update` 里取执行器上下文的字段：`orm.ctx(.user_id)`
pub fn ctx(comptime field: @EnumLiteral()) Fill {
    return .{ .ext = @tagName(field) };
}

fn contains(comptime list: []const []const u8, comptime s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// `.a` 或 `.{ .a, .b }` → 字段名列表（字段要存在）
fn fieldList(comptime E: type, comptime v: anytype, comptime what: []const u8) []const []const u8 {
    const names: []const []const u8 = if (@TypeOf(v) == @EnumLiteral()) &.{@tagName(v)} else blk: {
        var out: []const []const u8 = &.{};
        for (v) |f| out = out ++ &[_][]const u8{@tagName(f)};
        break :blk out;
    };
    for (names) |n| if (!@hasField(E, n)) @compileError(@typeName(E) ++ "." ++ what ++ ": no field '" ++ n ++ "'");
    return names;
}

pub fn relationOf(comptime E: type, comptime name: []const u8) ?Relation {
    if (!@hasDecl(E, "relations") or !@hasField(@TypeOf(E.relations), name)) return null;
    return @field(E.relations, name);
}

/// 路径用点连起来的关系名表示，"" 是根。
pub fn joinPath(comptime a: []const u8, comptime b: []const u8) []const u8 {
    return if (a.len == 0) b else a ++ "." ++ b;
}

/// 沿多对一路径走到的实体。
pub fn EntityAt(comptime E: type, comptime path: []const u8) type {
    if (path.len == 0) return E;
    const dot = std.mem.findScalar(u8, path, '.');
    const head = if (dot) |d| path[0..d] else path;
    const rest = if (dot) |d| path[d + 1 ..] else "";
    const rel = relationOf(E, head) orelse @compileError(@typeName(E) ++ " has no relation '" ++ head ++ "'");
    if (rel.kind != .one) @compileError("'" ++ head ++ "' is a to-many relation of " ++ @typeName(E) ++ "; use any / none / count");
    return EntityAt(rel.Target, rest);
}

/// 经过 LEFT JOIN 读出来的值都可能是 NULL。
pub fn Nullable(comptime T: type) type {
    return if (@typeInfo(T) == .optional) T else ?T;
}

// ───────── 元数据 ─────────

/// 一张表的元数据：由实体类型在编译期生成（`tableOf`），是普通的常量数据，运行期也能读。
/// 关系用指针互相指向（User ↔ Company）。
pub const Table = struct {
    /// 表名
    name: []const u8,
    /// 实体的类型名（报错用）
    entity: []const u8,
    fields: []const Field,
    relations: []const Rel,
    /// 软删除列：这张表出现的地方都加「没删」的条件，delete 改写成把它设成「删了」
    soft_delete: ?SoftDelete = null,
    /// 租户列：值取执行器上下文里同名（字段名）的字段
    tenant: ?Field = null,
    /// 乐观锁的版本列
    version: ?Field = null,
    on_insert: []const Auto = &.{},
    on_update: []const Auto = &.{},
    /// 数据权限（实体上的 `data_scope`）：按语句种类的条件，列的作用域是 self_scope
    data_scope: ?DataScope = null,

    /// 按语句种类的条件，null 是这种语句不加（如只给改、删加的条件：`.select = .{}`）
    pub const DataScope = struct { select: ?Expr, update: ?Expr, delete: ?Expr };

    /// 字段名 → 列名
    pub fn column(t: *const Table, field: []const u8) ?[]const u8 {
        for (t.fields) |f| if (std.mem.eql(u8, f.name, field)) return f.column;
        return null;
    }

    pub fn relation(t: *const Table, name: []const u8) ?*const Rel {
        for (t.relations) |*r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }
};

pub const Field = struct { name: []const u8, column: []const u8 };

/// 软删除列和它的写法：可空整数列写删除时间（Unix 毫秒）、可空时刻列写当前时刻（没删是 NULL），布尔列写 TRUE（没删是 FALSE）
pub const SoftDelete = struct {
    field: []const u8,
    column: []const u8,
    mark: enum { millis, timestamp, flag },
};

/// 写入时自动填的一列
pub const Auto = struct { field: []const u8, column: []const u8, value: Fill };

/// 关系：本表的 from 列 = 目标表的 to 列（都是列名）；多对多是本表.from = 中间表.through_from，中间表.through_to = 目标.to。
pub const Rel = struct {
    name: []const u8,
    kind: RelKind,
    target: *const Table,
    from: []const u8,
    to: []const u8,
    through: ?*const Table = null,
    through_from: []const u8 = "",
    through_to: []const u8 = "",
};

/// 实体的元数据（每个实体一份）。
pub fn tableOf(comptime E: type) *const Table {
    return &Meta(E).table;
}

/// 实体 E 的关系 name 的元数据。
pub fn relMeta(comptime E: type, comptime name: []const u8) *const Rel {
    return comptime tableOf(E).relation(name) orelse @compileError(@typeName(E) ++ " has no relation '" ++ name ++ "'");
}

fn Meta(comptime E: type) type {
    return struct {
        const field_names = @typeInfo(E).@"struct".field_names;
        const rel_names = if (@hasDecl(E, "relations")) @typeInfo(@TypeOf(E.relations)).@"struct".field_names else &.{};
        const fields: [field_names.len]Field = blk: {
            var out: [field_names.len]Field = undefined;
            for (field_names, &out) |f, *o| o.* = .{ .name = f, .column = columnName(E, f) };
            break :blk out;
        };
        const rels: [rel_names.len]Rel = blk: {
            var out: [rel_names.len]Rel = undefined;
            for (rel_names, &out) |n, *o| {
                const r: Relation = @field(E.relations, n);
                o.* = .{ .name = n, .kind = r.kind, .target = tableOf(r.Target), .from = columnName(E, r.from), .to = columnName(r.Target, r.to) };
                if (r.Through != void) {
                    o.through = tableOf(r.Through);
                    o.through_from = columnName(r.Through, r.through_from);
                    o.through_to = columnName(r.Through, r.through_to);
                }
            }
            break :blk out;
        };
        const table: Table = .{
            .name = E.table,
            .entity = @typeName(E),
            .fields = &fields,
            .relations = &rels,
            .soft_delete = if (@hasDecl(E, "soft_delete")) softDelete(E) else null,
            .tenant = if (@hasDecl(E, "tenant")) fieldMeta(E, E.tenant, "tenant") else null,
            .version = if (@hasDecl(E, "optimistic_lock")) versionMeta(E) else null,
            .on_insert = autoFills(E, "on_insert"),
            .on_update = autoFills(E, "on_update"),
            .data_scope = if (@hasDecl(E, "data_scope")) dataScopeOf(E) else null,
        };
    };
}

/// 实体的数据权限 `pub const data_scope = .{ refs.note_self.created_by.eq(chain.ctxValue(.user_id)) };` 在编译期降成 IR。
/// `refs.xxx_self` 是「这张表本身」的引用（作用域 self_scope，refgen 生成）；条件里的常量变成 SQL 字面量，运行期的值用 `chain.ctxValue`。
/// 按语句种类给不同的条件时写成 `.{ .select = .{…}, .update = .{…}, .delete = .{…} }`，没写的种类用 select 的条件；
/// 某种给空的 `.{}` 是这种语句不加条件（如只给改、删加：`.select = .{}`）
fn dataScopeOf(comptime E: type) Table.DataScope {
    comptime {
        const v = E.data_scope;
        const info = @typeInfo(@TypeOf(v)).@"struct";
        if (info.is_tuple) {
            const e = scopeExpr(E, v) orelse @compileError(@typeName(E) ++ ".data_scope returns no condition");
            return .{ .select = e, .update = e, .delete = e };
        }
        for (info.field_names) |f| if (std.meta.stringToEnum(StatementKind, f) == null) @compileError(@typeName(E) ++ ".data_scope: '" ++ f ++ "' is not select / update / delete");
        if (!@hasField(@TypeOf(v), "select")) @compileError(@typeName(E) ++ ".data_scope: a per-kind data_scope needs .select (the default for the other kinds)");
        const select = scopeExpr(E, v.select);
        return .{
            .select = select,
            .update = if (@hasField(@TypeOf(v), "update")) scopeExpr(E, v.update) else select,
            .delete = if (@hasField(@TypeOf(v), "delete")) scopeExpr(E, v.delete) else select,
        };
    }
}

fn scopeExpr(comptime E: type, comptime conds: anytype) ?Expr {
    var lw: Lower = .{};
    var items: []const Expr = &.{};
    for (@typeInfo(@TypeOf(conds)).@"struct".field_names) |i| {
        const C = @FieldType(@TypeOf(conds), i);
        if (@typeInfo(C) != .@"struct" or !@hasDecl(C, "lower")) @compileError(@typeName(E) ++ ".data_scope: item " ++ i ++ " is not a condition");
        items = items ++ &[_]Expr{C.lower(&.{i}, &lw)};
    }
    if (items.len == 0) return null;
    // 规则是元数据，渲染时没有值可取：条件里的常量（true、"public"）在编译期变成 SQL 字面量
    var lits: [lw.srcs.len]Expr = undefined;
    for (lw.srcs, &lits) |s, *l| {
        if (s.presence) @compileError(@typeName(E) ++ ".data_scope: optional conditions are not allowed");
        const v = valueAtPath(conds, s.path);
        l.* = .{ .lit = sqlLiteral(E, if (s.pattern != .none and v == .text) .{ .text = comptimePattern(v.text, s.pattern) } else v) };
    }
    const fixed = lits;
    return substitute(E, allOf(items), &fixed);
}

fn valueAtPath(comptime v: anytype, comptime path: []const []const u8) Value {
    if (path.len == 0) return toValue(v);
    if (std.mem.eql(u8, path[0], "?")) return if (v) |x| valueAtPath(x, path[1..]) else .null;
    return valueAtPath(@field(v, path[0]), path[1..]);
}

fn sqlLiteral(comptime E: type, comptime v: Value) []const u8 {
    return switch (v) {
        .null => "NULL",
        .int => |x| std.fmt.comptimePrint("{d}", .{x}),
        .float => |x| std.fmt.comptimePrint("{d}", .{x}),
        .boolean => |x| if (x) "TRUE" else "FALSE",
        .text => |s| blk: {
            // MySQL 默认把反斜杠当转义，两个库写法不一致：不收
            if (std.mem.findScalar(u8, s, '\\') != null) @compileError(@typeName(E) ++ ".data_scope: string constants with a backslash are not supported");
            var out: []const u8 = "'";
            for (s) |ch| out = out ++ (if (ch == '\'') "''" else &[_]u8{ch});
            break :blk out ++ "'";
        },
        .list => @compileError(@typeName(E) ++ ".data_scope: lists are not supported"),
    };
}

/// 参数换成字面量，同时检查只用了这张表自己的列（导航、子查询先不支持：隐式 join 进来的表没有自己的作用域）
fn substitute(comptime E: type, comptime e: Expr, comptime lits: []const Expr) Expr {
    const S = struct {
        fn one(comptime x: *const Expr) *const Expr {
            return box(Expr, substitute(E, x.*, lits));
        }
        fn many(comptime xs: []const Expr) []const Expr {
            var out: []const Expr = &.{};
            for (xs) |x| out = out ++ &[_]Expr{substitute(E, x, lits)};
            return out;
        }
    };
    return switch (e) {
        .col => |r| if (std.mem.eql(u8, r.scope, self_scope) and r.path.len == 0) e else @compileError(@typeName(E) ++ ".data_scope can only use the table's own columns (navigations are not supported yet)"),
        .param => |i| lits[i],
        .lit, .ctx => e,
        .cmp => |x| .{ .cmp = .{ .op = x.op, .l = S.one(x.l), .r = S.one(x.r) } },
        .all => |xs| .{ .all = S.many(xs) },
        .any => |xs| .{ .any = S.many(xs) },
        .not => |x| .{ .not = S.one(x) },
        .is_null => |x| .{ .is_null = .{ .e = S.one(x.e), .negated = x.negated } },
        .in_list => |x| .{ .in_list = .{ .e = S.one(x.e), .items = S.many(x.items), .negated = x.negated } },
        .between => |x| .{ .between = .{ .e = S.one(x.e), .lo = S.one(x.lo), .hi = S.one(x.hi) } },
        .func => |x| .{ .func = .{ .name = x.name, .args = S.many(x.args) } },
        .arith => |x| .{ .arith = .{ .op = x.op, .l = S.one(x.l), .r = S.one(x.r) } },
        else => @compileError(@typeName(E) ++ ".data_scope: subqueries, aggregates and window functions are not supported"),
    };
}

fn fieldMeta(comptime E: type, comptime v: @EnumLiteral(), comptime what: []const u8) Field {
    const name = @tagName(v);
    if (!@hasField(E, name)) @compileError(@typeName(E) ++ "." ++ what ++ ": no field '" ++ name ++ "'");
    return .{ .name = name, .column = columnName(E, name) };
}

/// 软删除列的类型决定写法：`?整数`（删除时间，Unix 毫秒）、`?orm.DateTime`（删除时刻）、`bool`（删了没有）
fn softDelete(comptime E: type) SoftDelete {
    const c = columnName(E, E.soft_delete);
    const F = @FieldType(E, E.soft_delete);
    const mark: @FieldType(SoftDelete, "mark") = if (F == bool) .flag else if (@typeInfo(F) == .optional and @typeInfo(Unwrap(F)) == .int) .millis else if (F == ?DateTime) .timestamp else @compileError(@typeName(E) ++ ".soft_delete: '" ++ E.soft_delete ++ "' must be a bool (true = deleted), a nullable integer (the deletion time in Unix milliseconds) or a ?orm.DateTime");
    return .{ .field = E.soft_delete, .column = c, .mark = mark };
}

fn versionMeta(comptime E: type) Field {
    const f = fieldMeta(E, E.optimistic_lock, "optimistic_lock");
    if (@typeInfo(@FieldType(E, f.name)) != .int) @compileError(@typeName(E) ++ ".optimistic_lock: '" ++ f.name ++ "' must be a non-null integer column");
    return f;
}

/// `on_insert` / `on_update` 的声明 → 元数据。函数记成 `@on_insert.字段`，渲染时前端调用它
fn autoFills(comptime E: type, comptime decl: []const u8) []const Auto {
    comptime {
        if (!@hasDecl(E, decl)) return &.{};
        const rules = @field(E, decl);
        var out: []const Auto = &.{};
        for (@typeInfo(@TypeOf(rules)).@"struct".field_names) |f| {
            const column = columnName(E, f);
            const V = @TypeOf(@field(rules, f));
            const fill: Fill = if (@typeInfo(V) == .@"fn") .{ .ext = "@" ++ decl ++ "." ++ f } else if (V == Fill) @field(rules, f) else @compileError(@typeName(E) ++ "." ++ decl ++ "." ++ f ++ ": the value must be orm.now, orm.ctx(.field) or a function");
            const C = Unwrap(@FieldType(E, f));
            // orm.now：整数列写 Unix 毫秒，时刻列写库里的当前时刻
            const value: Fill = if (fill != .now or @typeInfo(C) == .int) fill else if (C == DateTime) .{ .sql = "CURRENT_TIMESTAMP" } else @compileError(@typeName(E) ++ "." ++ decl ++ "." ++ f ++ ": orm.now needs an integer (Unix milliseconds) or orm.DateTime column");
            out = out ++ &[_]Auto{.{ .field = f, .column = column, .value = value }};
        }
        return out;
    }
}

// ───────── 值和类型检查 ─────────

pub const Value = union(enum) {
    null,
    int: i64,
    float: f64,
    text: []const u8,
    boolean: bool,
    /// 一组值：PG 传数组参数（`= ANY($1)`），MySQL 展开成 `IN (?, ?, …)`
    list: []const Value,
};

pub fn toValue(v: anytype) Value {
    const T = @TypeOf(v);
    if (T == Value) return v;
    if (T == []const Value or T == []Value) return .{ .list = v };
    return switch (@typeInfo(T)) {
        .null => .null,
        .optional => if (v) |x| toValue(x) else .null,
        .int, .comptime_int => .{ .int = @intCast(v) },
        .float, .comptime_float => .{ .float = v },
        .bool => .{ .boolean = v },
        .@"enum", .enum_literal => .{ .text = @tagName(v) },
        .pointer => .{ .text = v },
        else => @compileError("unsupported parameter type " ++ @typeName(T)),
    };
}

/// 一行 → 结果里的一个字段（列类型自己的 fromSql、JSON、枚举、标量，见 types.decode）。
pub fn fromValue(comptime T: type, arena: std.mem.Allocator, v: Value) !T {
    return types.decode(T, arena, v);
}

pub fn Unwrap(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

pub fn isString(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

/// 参数能不能和这一列比较（`what` 用在报错里，如 "User.age >="）。
pub fn checkOperand(comptime ColT: type, comptime V: type, comptime what: []const u8) void {
    const C = Unwrap(ColT);
    const W = Unwrap(V);
    if (W == CtxAny) return;
    // 自己声明编解码的类型：同类型，或它的 acceptsOperand 认的；JSON 列只和同类型比
    const ok = if (types.isCustom(C)) W == C or (@hasDecl(C, "acceptsOperand") and C.acceptsOperand(W)) else if (types.isJson(C)) W == C else switch (@typeInfo(C)) {
        .int => @typeInfo(W) == .int or W == comptime_int,
        .float => @typeInfo(W) == .float or @typeInfo(W) == .int or W == comptime_int or W == comptime_float,
        .bool => W == bool,
        .@"enum" => W == C or W == @EnumLiteral(),
        else => if (isString(C)) isString(W) else false,
    };
    if (!ok) @compileError(what ++ ": column type " ++ @typeName(ColT) ++ " is not comparable with " ++ @typeName(V));
}

// ───────── IR ─────────

pub const CmpOp = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    like,
    /// LIKE 右边 + '%'（右边是列或表达式时；是值时前端降成 like + 模式参数，见 Src.pattern）
    starts_with,
    /// LIKE '%' + 参数
    ends_with,
    /// LIKE '%' + 参数 + '%'
    contains,
    /// 等于一组值里的一个（右边是 list 参数）：include 的第二条查询按父键批量取
    eq_any,
    /// NOT LIKE（notStartsWith / notEndsWith，右边是模式参数）
    not_like,
    /// 忽略大小写的 LIKE（PG 的 ILIKE）
    ilike,
    /// 正则（PG 的 ~ / ~*）
    regex,
    iregex,
    /// NULL 安全的相等（IS NOT DISTINCT FROM）：NULL 和 NULL 相等
    not_distinct,
    // 下面几个只在前端用：右边是值时降 IR 换成 not_like / ilike + 模式参数（Src.pattern）
    not_starts_with,
    not_ends_with,
    starts_with_ci,
    ends_with_ci,
    contains_ci,
};

/// 列引用：哪个作用域（根是 ""，一对多子查询、显式 join 各有自己的名字）、作用域里的多对一路径、字段名。
pub const ColRef = struct { scope: []const u8, path: []const u8, field: []const u8 };

/// 一对多导航产生的相关子查询。
pub const Sub = struct {
    /// 子查询自己的作用域名；列引用按名字找最近的那一层
    scope: []const u8,
    /// 一对多关系在哪：外层作用域 + 多对一路径 + 关系名
    outer_scope: []const u8,
    outer_path: []const u8,
    relation: []const u8,
    /// 子查询里的条件（AND）
    cond: []const Expr = &.{},
};

pub const Expr = union(enum) {
    col: ColRef,
    /// 参数：语句的参数值里的第几个
    param: u16,
    /// 受信任的 SQL 片段（各库通用的写法）
    lit: []const u8,
    cmp: struct { op: CmpOp, l: *const Expr, r: *const Expr },
    all: []const Expr,
    any: []const Expr,
    not: *const Expr,
    is_null: struct { e: *const Expr, negated: bool },
    in_list: struct { e: *const Expr, items: []const Expr, negated: bool = false },
    between: struct { e: *const Expr, lo: *const Expr, hi: *const Expr },
    /// SQL 函数：name 是标准写法（LOWER、LENGTH …），各库不一样的由方言换掉
    func: struct { name: []const u8, args: []const Expr },
    /// 窗口函数：e OVER (PARTITION BY … ORDER BY … 帧)，只能在 select / orderBy 里；frame 是受信任的帧子句（ROWS BETWEEN …）
    window: struct { e: *const Expr, partition: []const Expr, order: []const Order, frame: []const u8 = "" },
    exists: struct { sub: *const Sub, negated: bool },
    count: *const Sub,
    /// 一对多上的聚合子查询：(SELECT SUM(arg) FROM …)，arg 在子查询的作用域里
    sub_agg: struct { sub: *const Sub, op: AggOp, arg: *const Expr },
    arith: struct { op: ArithOp, l: *const Expr, r: *const Expr },
    /// 聚合；arg 是 null 时是 COUNT(*)；filter 是 PG 的 FILTER (WHERE …)（只数满足条件的行）
    agg: struct { op: AggOp, arg: ?*const Expr, filter: []const Expr = &.{} },
    /// 可选条件：参数值里第 `when` 个是 null 时整条跳过；只能出现在顶层 AND 里和 limit / offset 上
    optional: struct { when: u16, e: *const Expr },
    /// 执行器上下文的字段（`chain.ctxValue(.user_id)`）：规划器当成上下文参数，渲染时从执行器的上下文取值
    ctx: []const u8,
    /// SQL 模板：`parts[0] args[0] parts[1] args[1] … parts[n]`（parts 比 args 多一个）。函数库、CASE、CAST、
    /// STRING_AGG 这类写法各异的都用它（按 PG 写）。kind 告诉规划器它是不是聚合 / 窗口函数
    sql: struct { parts: []const []const u8, args: []const Expr, kind: SqlKind = .plain },
};

pub const SqlKind = enum { plain, aggregate, window };

/// SQL 模板节点：`orm.sqlExpr(&.{ "LPAD(", ", ", ")" }, &.{ x, n })`
pub fn sqlExpr(comptime parts: []const []const u8, comptime args: []const Expr) Expr {
    if (parts.len != args.len + 1) @compileError("sqlExpr: parts must be one more than args");
    return .{ .sql = .{ .parts = parts, .args = args } };
}

/// `chain.ctxValue` 的列类型：值的类型在渲染时才知道（上下文的字段），编译期的比较检查放行
pub const CtxAny = struct {};

/// 实体声明里「这张表本身」的作用域名（data_scope 的条件）：规划器写出条件时换成表在语句里的别名
pub const self_scope = "~self";

/// 语句的种类（data_scope 可以按它给不同的条件）
pub const StatementKind = enum { select, update, delete };

pub const ArithOp = enum { add, sub, mul, div };

/// expr：参数本身就是聚合表达式（STRING_AGG 这类模板），一对多的聚合子查询里原样写
pub const AggOp = enum { count, sum, avg, max, min, count_distinct, expr };

pub fn box(comptime T: type, comptime v: T) *const T {
    return &v;
}

pub fn col(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8) Expr {
    return .{ .col = .{ .scope = scope, .path = path, .field = field } };
}

pub fn cmp(comptime op: CmpOp, comptime l: Expr, comptime r: Expr) Expr {
    return .{ .cmp = .{ .op = op, .l = box(Expr, l), .r = box(Expr, r) } };
}

pub fn allOf(comptime items: []const Expr) Expr {
    return if (items.len == 1) items[0] else .{ .all = items };
}

/// 参数从哪里来：调用方的值里的字段路径（"?" 是穿过可空值）。
/// presence 是可选条件用的：取的不是值，而是这个可空值在不在（不在就是 null）。
/// pattern：参数是 startsWith / endsWith / contains 要找的文字，取值时转义里面的 `\ % _` 再加上 `%`（同 easy-query-ts），
/// SQL 里就是 `列 LIKE $n`（PG、MySQL 的 LIKE 默认转义符都是反斜杠）。
/// list：路径尽头是切片，取值时每个元素各自编码，合成一个 `.list`（`in(切片)`：PG 一个数组参数）。
/// elem：list 的元素是结构体时取它的这个字段（复合主键的 whereKeys 每列一个数组）。
pub const Src = struct { path: []const []const u8, presence: bool = false, pattern: Pattern = .none, list: bool = false, elem: []const u8 = "" };

pub const Pattern = enum { none, prefix, suffix, contains };

/// 要找的文字 → LIKE 的模式：转义 `\ % _`，按种类加 `%`。不是文字（NULL）原样返回
pub fn likePattern(arena: std.mem.Allocator, v: Value, p: Pattern) !Value {
    if (v != .text or p == .none) return v;
    var out: std.ArrayList(u8) = .empty;
    if (p != .prefix) try out.append(arena, '%');
    for (v.text) |ch| {
        if (ch == '\\' or ch == '%' or ch == '_') try out.append(arena, '\\');
        try out.append(arena, ch);
    }
    if (p != .suffix) try out.append(arena, '%');
    return .{ .text = out.items };
}

/// 同 likePattern，编译期用（data_scope 里的常量）
fn comptimePattern(comptime s: []const u8, comptime p: Pattern) []const u8 {
    var out: []const u8 = if (p != .prefix) "%" else "";
    for (s) |ch| out = out ++ (if (ch == '\\' or ch == '%' or ch == '_') "\\" else "") ++ &[_]u8{ch};
    return out ++ (if (p != .suffix) "%" else "");
}

/// 降 IR 时记参数：每个参数一个 Src，Expr 里的 `.param` / `.optional.when` 是它的序号。
pub const Lower = struct {
    srcs: []const Src = &.{},

    pub fn param(comptime self: *Lower, comptime path: []const []const u8) Expr {
        return .{ .param = self.add(.{ .path = path }) };
    }

    /// 一组值的参数：路径尽头是切片（见 Src.list）
    pub fn list(comptime self: *Lower, comptime path: []const []const u8) Expr {
        return .{ .param = self.add(.{ .path = path, .list = true }) };
    }

    /// 同 list，取每个元素的字段 elem
    pub fn listOf(comptime self: *Lower, comptime path: []const []const u8, comptime elem: []const u8) Expr {
        return .{ .param = self.add(.{ .path = path, .list = true, .elem = elem }) };
    }

    /// LIKE 的模式参数：取值时转义、加 `%`（见 Src.pattern）
    pub fn pattern(comptime self: *Lower, comptime path: []const []const u8, comptime p: Pattern) Expr {
        return .{ .param = self.add(.{ .path = path, .pattern = p }) };
    }

    /// 可选条件：path 上的可空值是 null 时跳过 e
    pub fn optional(comptime self: *Lower, comptime path: []const []const u8, comptime e: Expr) Expr {
        return .{ .optional = .{ .when = self.add(.{ .path = path, .presence = true }), .e = box(Expr, e) } };
    }

    fn add(comptime self: *Lower, comptime src: Src) u16 {
        self.srcs = self.srcs ++ &[_]Src{src};
        return self.srcs.len - 1;
    }
};

pub const Order = struct { e: Expr, desc: bool = false };

/// select 的一列：表达式 AS 名字（解码时按名字对字段）
pub const Column = struct { e: Expr, as: []const u8 };

pub const JoinKind = enum { inner, left };

/// 显式 join：一张表以自己的作用域名（别名）进来，它的列和导航和根表一样用。
pub const JoinSpec = struct { kind: JoinKind, table: *const Table, scope: []const u8, on: []const Expr };

pub const SelectSpec = struct {
    table: *const Table,
    /// 根表的作用域名：include 的第二条查询里，根表就是外层一对多导航的元素（列引用的作用域是那个导航的名字）
    root_scope: []const u8 = "",
    /// 根表是多对多导航的元素时（toList 的第二条查询），JOIN 中间表，列引用用 through_path 指它
    via: ?*const Rel = null,
    joins: []const JoinSpec = &.{},
    /// null = 实体的全部列
    columns: ?[]const Column = null,
    /// 顶层 AND
    where: []const Expr = &.{},
    group_by: []const Expr = &.{},
    having: []const Expr = &.{},
    order_by: []const Order = &.{},
    /// limit / offset 可以是 `.optional`：值为 null 就不写
    limit: ?Expr = null,
    offset: ?Expr = null,
    /// 实体声明的过滤条件（软删除、租户）开没开：根表、JOIN、子查询都加；`.without(.tenant)` 关掉
    filters: Filters = .{},
    /// 行锁（锁根表查到的行）
    lock: Lock = .none,
    /// SELECT DISTINCT；distinct_on 不空时是 PG 的 DISTINCT ON（这几个键排在 ORDER BY 最前面）
    distinct: bool = false,
    distinct_on: []const Expr = &.{},
    /// GROUP BY ROLLUP (…) / CUBE (…)
    group_mode: GroupMode = .plain,
    /// 优化器提示：`SELECT /*+ … */`（PG 要装 pg_hint_plan）
    hint: []const u8 = "",
    /// 每组前 n 条（导航上的 limit / first、查询的 perGroup）：按 partition 分组、按 order 编号（加一列 `__rn`），
    /// 规划器在外面包一层 `SELECT * FROM (…) t_rn WHERE t_rn.__rn <= n`。查询自己的 order_by、limit、offset 在外层
    /// （order_by 的表达式在里层各加一列 `__o0`、`__o1`…，外层按它们排）
    per_group: ?PerGroup = null,
    /// 数里层查询的行数：`SELECT COUNT(*) AS v FROM (…) t_g`（分组查询、perGroup 的 count / toPage）
    count_rows: bool = false,
    /// 递归取下级 / 上级：前面加 `WITH RECURSIVE t_tree`，根表限定在它找到的行里（`主键 IN (SELECT node FROM t_tree)`）
    tree: ?Tree = null,
    /// 动态排序的候选（sortBy）：选了哪些、倒不倒序在参数值的第 sort_param 个里（sql.sortCode 打包的整数，null 是没选），
    /// 排在 order_by 前面
    sorts: []const Expr = &.{},
    sort_param: u16 = 0,
    /// 前端的参数个数：规划器加的上下文参数（Template.ctx）从这个序号往后排
    params: u16 = 0,

    pub const PerGroup = struct { partition: []const Expr, order: []const Order, limit: Expr };
    pub const Lock = enum { none, update, update_nowait, update_skip_locked, no_key_update, share };
    pub const GroupMode = enum { plain, rollup, cube };
    /// key / parent 是字段名（主键和指向父节点的列）；start 是从哪个节点开始（self 时含它自己），max_depth 是最多几层
    pub const Tree = struct { dir: enum { descendants, ancestors }, key: []const u8, parent: []const u8, start: Expr, max_depth: Expr, self: bool = false };
};

/// 增删改。insert 的 set 是列和值，update 的 set 是 SET 子句；update / delete 没有条件时拒绝执行。
pub const WriteSpec = struct {
    kind: enum { insert, update, delete },
    table: *const Table,
    set: []const Assign = &.{},
    where: []const Expr = &.{},
    /// insert 的冲突处理（upsert）
    conflict: ?Conflict = null,
    /// insert 返回的列（字段名）；MySQL 没有 RETURNING，自增主键由驱动从响应里取
    returning: []const []const u8 = &.{},
    /// 多行 insert：VALUES 的那一组按行重复，set 里的参数是一行的（sql.renderRows 逐行取值）
    batch: bool = false,
    /// 同 SelectSpec。软删除开着时 delete 改写成 UPDATE；过滤条件不算作 update / delete 的条件
    filters: Filters = .{},
    params: u16 = 0,

    pub const Assign = struct { field: []const u8, e: Expr };
    /// 冲突的列（字段名，主键或唯一约束）；update 是 null 时什么都不做，否则用这次要插入的值覆盖这几列
    pub const Conflict = struct { keys: []const []const u8, update: ?[]const []const u8 };
};

// ───────── 执行器的上下文 ─────────

/// 实体声明的过滤条件，可以按名字关掉：单条语句 `.without(.tenant)`，整个执行器 `db.without(.tenant)`。
/// 关掉软删除时 delete 是物理删除。
pub const Filter = enum { soft_delete, tenant, data_scope };

pub const Filters = struct {
    soft_delete: bool = true,
    tenant: bool = true,
    /// 数据权限（实体上的 data_scope）。管理员这类看全部的路径用 `db.without(.data_scope)`
    data_scope: bool = true,

    pub fn off(comptime f: Filters, comptime x: Filter) Filters {
        var out = f;
        @field(out, @tagName(x)) = false;
        return out;
    }

    /// 语句的开关和执行器的开关合起来：都开着才开
    pub fn both(comptime a: Filters, comptime b: Filters) Filters {
        return .{ .soft_delete = a.soft_delete and b.soft_delete, .tenant = a.tenant and b.tenant, .data_scope = a.data_scope and b.data_scope };
    }
};

/// 带上下文的执行器：`db.with(.{ .tenant_id = …, .user_id = … })`、`db.without(.tenant)`，查询和写入的写法不变。
/// 租户条件、`orm.ctx(.f)` 填的列从 `ctx` 里按字段名取值；实体要的字段 ctx 里没有时编译报错（不会漏掉租户条件）。
/// Inner 是指针（`*Db`、`*Tx`）时按值传；`begin()` 得到的带上下文的事务包着事务本身，和事务一样用：
/// `var tx = try db.begin(); defer tx.end(); … .toList(&tx, arena) …; try tx.commit();`。
pub fn Scoped(comptime Inner: type, comptime Ctx: type, comptime on: Filters) type {
    return struct {
        inner: Inner,
        ctx: Ctx,

        const Self = @This();
        const by_ptr = @typeInfo(Inner) == .pointer;
        const Base = if (by_ptr) @typeInfo(Inner).pointer.child else Inner;
        /// Inner 是指针时方法收值；是事务本身时收指针（要改它的状态）
        const Recv = if (by_ptr) Self else *Self;

        pub const dialect = Base.dialect;
        pub const filters = on;
        pub const transactional = @hasDecl(Base, "transactional") and Base.transactional;

        pub fn query(self: Recv, arena: std.mem.Allocator, text: []const u8, params: []const Value) ![]const []const Value {
            return self.inner.query(arena, text, params);
        }

        pub fn exec(self: Recv, arena: std.mem.Allocator, text: []const u8, params: []const Value) !u64 {
            return self.inner.exec(arena, text, params);
        }

        /// 事务 / 保存点，上下文和过滤开关跟着走
        pub fn begin(self: Recv) !Scoped(TxOf(Base), Ctx, on) {
            return .{ .inner = try self.inner.begin(), .ctx = self.ctx };
        }

        pub fn commit(self: Recv) !void {
            return self.inner.commit();
        }

        pub fn rollback(self: Recv) !void {
            return self.inner.rollback();
        }

        pub fn end(self: Recv) void {
            self.inner.end();
        }

        /// 关掉一个过滤条件（后台任务、管理端整段不按租户过滤）
        pub fn without(self: Recv, comptime f: Filter) Scoped(*Base, Ctx, on.off(f)) {
            return .{ .inner = if (by_ptr) self.inner else &self.inner, .ctx = self.ctx };
        }
    };
}

/// 执行器 begin() 得到的事务类型
fn TxOf(comptime Db: type) type {
    const R = @typeInfo(@TypeOf(Db.begin)).@"fn".return_type.?;
    return @typeInfo(R).error_union.payload;
}

test "元数据：关系互相指向，运行期也能顺着走" {
    const schema = @import("schema.zig");
    var t: *const Table = tableOf(schema.User);
    try std.testing.expectEqualStrings("t_user", t.name);
    t = t.relation("company").?.target;
    try std.testing.expectEqualStrings("t_company", t.name);
    t = t.relation("users").?.target;
    try std.testing.expectEqualStrings("t_user", t.name);
    const roles = tableOf(schema.User).relation("roles").?;
    try std.testing.expectEqualStrings("t_user_role", roles.through.?.name);
    try std.testing.expectEqualStrings("user_id", roles.through_from);
    try std.testing.expectEqualStrings("content", tableOf(schema.Comment).column("body").?);
    try std.testing.expectEqualStrings("deleted_at", tableOf(schema.Article).soft_delete.?.column);
}
