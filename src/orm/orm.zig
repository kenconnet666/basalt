//! ORM 的共用词汇：实体声明、元数据、值和 IR。
//!
//! 分工：
//! - 前端（chain.zig）在编译期做类型检查，把写法降成这里的 IR（`Expr`、`SelectSpec`、`WriteSpec`），
//!   参数只记「从调用方的值里怎么取」（`Src`）。
//! - 规划和渲染（sql.zig）只看 IR 和元数据（`Table`），都是不含 `type` 的普通数据：
//!   同一个规划器在编译期跑就是常量 SQL，在运行期跑就是动态查询。

const std = @import("std");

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
    /// 软删除列（列名）：这张表出现的地方都加 `列 IS NULL`
    soft_delete: ?[]const u8 = null,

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
            .soft_delete = if (@hasDecl(E, "soft_delete")) columnName(E, E.soft_delete) else null,
        };
    };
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

/// 一行 → 结果里的一个字段。
pub fn fromValue(comptime T: type, v: Value) !T {
    if (@typeInfo(T) == .optional) return if (v == .null) null else try fromValue(@typeInfo(T).optional.child, v);
    return switch (@typeInfo(T)) {
        .int => if (v == .int) @intCast(v.int) else error.TypeMismatch,
        .float => if (v == .float) @floatCast(v.float) else error.TypeMismatch,
        .bool => if (v == .boolean) v.boolean else error.TypeMismatch,
        else => if (T == []const u8 and v == .text) v.text else error.TypeMismatch,
    };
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
    const ok = switch (@typeInfo(C)) {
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
    /// LIKE 参数 + '%'（还没转义参数里的 % _）
    starts_with,
    /// LIKE '%' + 参数
    ends_with,
    /// LIKE '%' + 参数 + '%'
    contains,
    /// 等于一组值里的一个（右边是 list 参数）：include 的第二条查询按父键批量取
    eq_any,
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
    /// 窗口函数：e OVER (PARTITION BY … ORDER BY …)，只能在 select / orderBy 里
    window: struct { e: *const Expr, partition: []const Expr, order: []const Order },
    exists: struct { sub: *const Sub, negated: bool },
    count: *const Sub,
    /// 一对多上的聚合子查询：(SELECT SUM(arg) FROM …)，arg 在子查询的作用域里
    sub_agg: struct { sub: *const Sub, op: AggOp, arg: *const Expr },
    arith: struct { op: ArithOp, l: *const Expr, r: *const Expr },
    /// 聚合；arg 是 null 时是 COUNT(*)
    agg: struct { op: AggOp, arg: ?*const Expr },
    /// 可选条件：参数值里第 `when` 个是 null 时整条跳过；只能出现在顶层 AND 里和 limit / offset 上
    optional: struct { when: u16, e: *const Expr },
};

pub const ArithOp = enum { add, sub, mul, div };

pub const AggOp = enum { count, sum, avg, max, min };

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
pub const Src = struct { path: []const []const u8, presence: bool = false };

/// 降 IR 时记参数：每个参数一个 Src，Expr 里的 `.param` / `.optional.when` 是它的序号。
pub const Lower = struct {
    srcs: []const Src = &.{},

    pub fn param(comptime self: *Lower, comptime path: []const []const u8) Expr {
        return .{ .param = self.add(.{ .path = path }) };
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
    /// 实体声明的全局过滤（软删除）生不生效：根表、JOIN、子查询都加；withDeleted() 关掉
    filters: bool = true,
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

    pub const Assign = struct { field: []const u8, e: Expr };
    /// 冲突的列（字段名，主键或唯一约束）；update 是 null 时什么都不做，否则用这次要插入的值覆盖这几列
    pub const Conflict = struct { keys: []const []const u8, update: ?[]const []const u8 };
};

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
    try std.testing.expectEqualStrings("deleted_at", tableOf(schema.Article).soft_delete.?);
}
