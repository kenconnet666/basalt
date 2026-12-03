//! ORM DSL 实验的核心：实体反射、IR、隐式 join 的规划、SQL 模板和 PG 渲染。
//! 前端（chain.zig）把写法降到这里的 IR，规划和渲染只有一份。
//!
//! 分工：
//! - 编译期：前端把条件的「结构」降成 IR（列、运算、子查询），参数只记「从调用方的 args 里怎么取」；
//!   `compile` 规划别名和隐式 join，把 IR 渲成一串片段（文字 + 参数位）。
//! - 运行期：按片段拼出 SQL、取出参数值；顶层的可选条件（参数为 null 就整条跳过）在这里决定留不留。
//!   没有可选条件时整条 SQL 在编译期就是常量（`constant`）。

const std = @import("std");
const builtin = @import("builtin");

// ───────── 实体元数据 ─────────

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

// ───────── 值和类型检查 ─────────

pub const Value = union(enum) {
    null,
    int: i64,
    float: f64,
    text: []const u8,
    boolean: bool,
    /// 数组参数（PG 的 = ANY($1)）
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

fn Unwrap(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn isString(comptime T: type) bool {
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
    /// LIKE 参数 || '%'（实验里没转义参数里的 % _，正式版要转义）
    starts_with,
    /// LIKE '%' || 参数
    ends_with,
    /// LIKE '%' || 参数 || '%'
    contains,
    /// = ANY(数组参数)：include 的第二条查询按父键批量取
    eq_any,

    fn sql(op: CmpOp) []const u8 {
        return switch (op) {
            .eq => " = ",
            .ne => " <> ",
            .lt => " < ",
            .le => " <= ",
            .gt => " > ",
            .ge => " >= ",
            .like, .starts_with, .ends_with, .contains => " LIKE ",
            .eq_any => " = ANY",
        };
    }
};

/// 列引用：哪个作用域（根是 ""，一对多子查询各有自己的名字）、作用域里的多对一路径、字段名。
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
    /// 参数序号（本语句里从 0 起）
    param: u16,
    /// 受信任的 SQL 片段
    lit: []const u8,
    cmp: struct { op: CmpOp, l: *const Expr, r: *const Expr },
    all: []const Expr,
    any: []const Expr,
    not: *const Expr,
    is_null: struct { e: *const Expr, negated: bool },
    in_list: struct { e: *const Expr, items: []const Expr, negated: bool = false },
    between: struct { e: *const Expr, lo: *const Expr, hi: *const Expr },
    /// SQL 函数 NAME(args)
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
    /// 条件不成立时（参数为 null、或这一项本身是 null）整条跳过；只能出现在顶层 AND 里
    optional: struct { when: When, e: *const Expr },
};

pub const ArithOp = enum {
    add,
    sub,
    mul,
    div,

    fn sql(op: ArithOp) []const u8 {
        return switch (op) {
            .add => " + ",
            .sub => " - ",
            .mul => " * ",
            .div => " / ",
        };
    }
};

pub const AggOp = enum {
    count,
    sum,
    avg,
    max,
    min,

    fn sql(op: AggOp) []const u8 {
        return switch (op) {
            .count => "COUNT",
            .sum => "SUM",
            .avg => "AVG",
            .max => "MAX",
            .min => "MIN",
        };
    }
};

/// 可选条件什么时候留下：参数不是 null；或 args 里这条路径上的可空值不是 null（`if (x) |v| u.age.ge(v) else null`）
pub const When = union(enum) { param: u16, present: []const []const u8 };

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

/// 降 IR 时记参数：每个参数一条「从 args 里取值的字段路径」。
pub const Lower = struct {
    srcs: []const []const []const u8 = &.{},

    pub fn param(comptime self: *Lower, comptime src: []const []const u8) Expr {
        const idx = self.srcs.len;
        self.srcs = self.srcs ++ &[_][]const []const u8{src};
        return .{ .param = idx };
    }
};

pub const Order = struct { e: Expr, desc: bool = false };
pub const Column = struct { e: Expr, as: []const u8 };

pub const JoinKind = enum { inner, left };

/// 显式 join：一张表以自己的作用域名（别名）进来，它的列和导航和根表一样用。
pub const JoinSpec = struct { kind: JoinKind, Entity: type, scope: []const u8, on: []const Expr };

pub const SelectSpec = struct {
    Entity: type,
    /// 根表的作用域名：include 的第二条查询里，根表就是外层一对多导航的元素（列引用的作用域是那个导航的名字）
    root_scope: []const u8 = "",
    /// 根表是多对多导航的元素时（toList 的第二条查询），JOIN 中间表，列引用用 through_path 指它
    via: ?Relation = null,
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
    srcs: []const []const []const u8 = &.{},
};

/// 实体声明 `pub const soft_delete = "deleted_at";`：这张表出现的地方都加上 `那一列 IS NULL`（同 easy-query 的逻辑删除）。
fn softDeleteCond(comptime E: type, comptime alias: []const u8) ?[]const u8 {
    if (!@hasDecl(E, "soft_delete")) return null;
    return alias ++ "." ++ columnName(E, E.soft_delete) ++ " IS NULL";
}

// ───────── 编译期：规划和渲染成片段 ─────────

pub const Seg = union(enum) { text: []const u8, param: u16 };

pub const Template = struct {
    head: []const Seg,
    where: []const Item,
    tail: []const Seg,
    srcs: []const []const []const u8,
    /// 结果列（AS 后面的名字），解码时按它对字段
    columns: []const []const u8,
    /// update / delete：没有条件就拒绝执行
    require_where: bool = false,
    /// tail 后面可有可无的片段（LIMIT / OFFSET）：条件成立才写
    tail_opt: []const Item = &.{},

    pub const Item = struct { when: ?When, segs: []const Seg };
};

/// 增删改。insert 的 set 是列和值，update 的 set 是 SET 子句；update / delete 没有条件时拒绝执行。
pub const WriteSpec = struct {
    kind: enum { insert, update, delete },
    Entity: type,
    set: []const Assign = &.{},
    where: []const Expr = &.{},
    /// insert 的 ON CONFLICT
    conflict: ?Conflict = null,
    returning: []const []const u8 = &.{},
    srcs: []const []const []const u8 = &.{},

    pub const Assign = struct { field: []const u8, e: Expr };
    /// 冲突的列（主键或唯一约束）；update 是 null 时 DO NOTHING，否则用这次要插入的值覆盖这几列
    pub const Conflict = struct { keys: []const []const u8, update: ?[]const []const u8 };
};

fn text(comptime s: []const u8) []const Seg {
    return &.{.{ .text = s }};
}

const no_segs: []const Seg = &.{};

const JoinInfo = struct { path: []const u8, alias: []const u8, sql: []const u8 };

const Scope = struct {
    key: []const u8,
    Entity: type,
    alias: []const u8,
    joins: []const JoinInfo = &.{},
    /// 多对多的中间表（别名和实体）
    through_alias: []const u8 = "",
    Through: type = void,
};

const Compiler = struct {
    next_alias: u32 = 0,
    scopes: [8]Scope = undefined,
    depth: usize = 0,
    filters: bool = true,

    fn push(c: *Compiler, comptime key: []const u8, comptime E: type) void {
        c.scopes[c.depth] = .{ .key = key, .Entity = E, .alias = std.fmt.comptimePrint("t{d}", .{c.next_alias}) };
        c.next_alias += 1;
        c.depth += 1;
    }

    fn pop(c: *Compiler) Scope {
        c.depth -= 1;
        return c.scopes[c.depth];
    }

    fn findScope(c: *Compiler, comptime key: []const u8) usize {
        var i = c.depth;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, c.scopes[i].key, key)) return i;
        }
        @compileError("column refers to scope '" ++ key ++ "' which is not part of this statement");
    }

    /// 多对一路径的别名；第一次用到时加一个 LEFT JOIN（多对一的 LEFT JOIN 不改变行数）。
    fn pathAlias(c: *Compiler, si: usize, comptime path: []const u8) []const u8 {
        if (path.len == 0) return c.scopes[si].alias;
        for (c.scopes[si].joins) |j| if (std.mem.eql(u8, j.path, path)) return j.alias;
        const dot = std.mem.findScalarLast(u8, path, '.');
        const parent = if (dot) |d| path[0..d] else "";
        const name = if (dot) |d| path[d + 1 ..] else path;
        const parent_alias = c.pathAlias(si, parent);
        const PE = EntityAt(c.scopes[si].Entity, parent);
        const rel = relationOf(PE, name) orelse @compileError(@typeName(PE) ++ " has no relation '" ++ name ++ "'");
        if (rel.kind != .one) @compileError("'" ++ name ++ "' is a to-many relation; use any / none / count");
        const alias = std.fmt.comptimePrint("t{d}", .{c.next_alias});
        c.next_alias += 1;
        var sql: []const u8 = " LEFT JOIN " ++ rel.Target.table ++ " " ++ alias ++ " ON " ++ alias ++ "." ++
            columnName(rel.Target, rel.to) ++ " = " ++ parent_alias ++ "." ++ columnName(PE, rel.from);
        // 软删除的条件放进 ON：放 WHERE 会把关联不上的主表行也滤掉
        if (c.filters) if (softDeleteCond(rel.Target, alias)) |f| {
            sql = sql ++ " AND " ++ f;
        };
        c.scopes[si].joins = c.scopes[si].joins ++ &[_]JoinInfo{.{ .path = path, .alias = alias, .sql = sql }};
        return alias;
    }

    /// 给栈顶的作用域配上多对多的中间表，返回 `JOIN 中间表 ON 中间表.through_to = 元素.to`
    fn through(c: *Compiler, comptime rel: Relation) []const u8 {
        const sc = &c.scopes[c.depth - 1];
        const alias = std.fmt.comptimePrint("t{d}", .{c.next_alias});
        c.next_alias += 1;
        sc.through_alias = alias;
        sc.Through = rel.Through;
        return " INNER JOIN " ++ rel.Through.table ++ " " ++ alias ++ " ON " ++ alias ++ "." ++ columnName(rel.Through, rel.through_to) ++
            " = " ++ sc.alias ++ "." ++ columnName(rel.Target, rel.to);
    }

    fn colSql(c: *Compiler, comptime r: ColRef) []const u8 {
        const si = c.findScope(r.scope);
        if (std.mem.eql(u8, r.path, through_path)) {
            if (c.scopes[si].Through == void) @compileError("scope '" ++ r.scope ++ "' is not the element of a many-to-many relation");
            return c.scopes[si].through_alias ++ "." ++ columnName(c.scopes[si].Through, r.field);
        }
        const E = EntityAt(c.scopes[si].Entity, r.path);
        return c.pathAlias(si, r.path) ++ "." ++ columnName(E, r.field);
    }

    fn expr(c: *Compiler, comptime e: Expr) []const Seg {
        return switch (e) {
            .col => |r| text(c.colSql(r)),
            .param => |i| &.{.{ .param = i }},
            .lit => |s| text(s),
            .cmp => |x| switch (x.op) {
                .starts_with => c.expr(x.l.*) ++ text(" LIKE ") ++ c.expr(x.r.*) ++ text(" || '%'"),
                .ends_with => c.expr(x.l.*) ++ text(" LIKE '%' || ") ++ c.expr(x.r.*),
                .contains => c.expr(x.l.*) ++ text(" LIKE '%' || ") ++ c.expr(x.r.*) ++ text(" || '%'"),
                .eq_any => c.expr(x.l.*) ++ text(" = ANY(") ++ c.expr(x.r.*) ++ text(")"),
                else => c.expr(x.l.*) ++ text(x.op.sql()) ++ c.expr(x.r.*),
            },
            .all => |items| c.list(items, " AND ", .any),
            .any => |items| c.list(items, " OR ", .all),
            .not => |x| text("NOT (") ++ c.expr(x.*) ++ text(")"),
            .is_null => |x| c.expr(x.e.*) ++ text(if (x.negated) " IS NOT NULL" else " IS NULL"),
            .in_list => |x| blk: {
                var s: []const Seg = c.expr(x.e.*) ++ text(if (x.negated) " NOT IN (" else " IN (");
                for (x.items, 0..) |item, i| s = s ++ (if (i > 0) text(", ") else no_segs) ++ c.expr(item);
                break :blk s ++ text(")");
            },
            .between => |x| c.expr(x.e.*) ++ text(" BETWEEN ") ++ c.expr(x.lo.*) ++ text(" AND ") ++ c.expr(x.hi.*),
            .func => |x| blk: {
                var s: []const Seg = text(x.name ++ "(");
                for (x.args, 0..) |a, i| s = s ++ (if (i > 0) text(", ") else no_segs) ++ c.expr(a);
                break :blk s ++ text(")");
            },
            .window => |x| blk: {
                var s: []const Seg = c.expr(x.e.*) ++ text(" OVER (");
                for (x.partition, 0..) |p, i| s = s ++ text(if (i == 0) "PARTITION BY " else ", ") ++ c.expr(p);
                for (x.order, 0..) |o, i| s = s ++ text(if (i == 0) (if (x.partition.len > 0) " ORDER BY " else "ORDER BY ") else ", ") ++ c.expr(o.e) ++ (if (o.desc) text(" DESC") else no_segs);
                break :blk s ++ text(")");
            },
            .exists => |x| text(if (x.negated) "NOT EXISTS (" else "EXISTS (") ++ c.sub(x.sub.*, .one) ++ text(")"),
            .count => |s| text("(") ++ c.sub(s.*, .count) ++ text(")"),
            .sub_agg => |x| text("(") ++ c.sub(x.sub.*, .{ .agg = .{ .op = x.op, .arg = x.arg } }) ++ text(")"),
            .arith => |x| text("(") ++ c.expr(x.l.*) ++ text(x.op.sql()) ++ c.expr(x.r.*) ++ text(")"),
            .agg => |x| text(x.op.sql() ++ "(") ++ (if (x.arg) |a| c.expr(a.*) else text("*")) ++ text(")"),
            .optional => @compileError("optional predicates (skipped when the parameter is null) are only allowed as top-level AND items"),
        };
    }

    /// 连接一组条件；`wrap` 种类的子项加括号（AND 里的 OR 必须加；OR 里的 AND 也加，读起来清楚）。
    fn list(c: *Compiler, comptime items: []const Expr, comptime sep: []const u8, comptime wrap: std.meta.Tag(Expr)) []const Seg {
        var s: []const Seg = &.{};
        for (items, 0..) |item, i| {
            if (i > 0) s = s ++ text(sep);
            s = s ++ if (item == wrap) text("(") ++ c.expr(item) ++ text(")") else c.expr(item);
        }
        return s;
    }

    /// 顶层 AND 的一项：OR 要加括号。
    fn andItem(c: *Compiler, comptime e: Expr) []const Seg {
        return if (e == .any) text("(") ++ c.expr(e) ++ text(")") else c.expr(e);
    }

    const SubSelect = union(enum) { one, count, agg: struct { op: AggOp, arg: *const Expr } };

    fn sub(c: *Compiler, comptime s: Sub, comptime select: SubSelect) []const Seg {
        const oi = c.findScope(s.outer_scope);
        const outer_alias = c.pathAlias(oi, s.outer_path);
        const OE = EntityAt(c.scopes[oi].Entity, s.outer_path);
        const rel = relationOf(OE, s.relation) orelse @compileError(@typeName(OE) ++ " has no relation '" ++ s.relation ++ "'");
        if (rel.kind != .many) @compileError("'" ++ s.relation ++ "' is a to-one relation; compare its columns directly");
        c.push(s.scope, rel.Target);
        const inner_alias = c.scopes[c.depth - 1].alias;
        // 一对多：元素.to = 外层.from；多对多：JOIN 中间表，中间表.through_from = 外层.from
        const via = if (rel.Through != void) c.through(rel) else "";
        const key = if (rel.Through != void) c.scopes[c.depth - 1].through_alias ++ "." ++ columnName(rel.Through, rel.through_from) else inner_alias ++ "." ++ columnName(rel.Target, rel.to);
        var cond: []const Seg = text(key ++ " = " ++ outer_alias ++ "." ++ columnName(OE, rel.from));
        if (c.filters) if (softDeleteCond(rel.Target, inner_alias)) |f| {
            cond = cond ++ text(" AND " ++ f);
        };
        for (s.cond) |x| cond = cond ++ text(" AND ") ++ c.andItem(x);
        // 聚合的参数在子查询的作用域里渲染（可能用到子表上的多对一路径，要先于 pop 加 JOIN）
        const sel: []const Seg = switch (select) {
            .one => text("SELECT 1"),
            .count => text("SELECT COUNT(*)"),
            .agg => |a| text("SELECT " ++ a.op.sql() ++ "(") ++ c.expr(a.arg.*) ++ text(")"),
        };
        const sc = c.pop();
        var from: []const u8 = " FROM " ++ rel.Target.table ++ " " ++ sc.alias ++ via;
        for (sc.joins) |j| from = from ++ j.sql;
        return sel ++ text(from ++ " WHERE ") ++ cond;
    }
};

/// 表达式里有没有窗口函数（WHERE / HAVING / GROUP BY 里不许有）
fn hasWindow(comptime e: Expr) bool {
    return switch (e) {
        .window => true,
        .cmp => |x| hasWindow(x.l.*) or hasWindow(x.r.*),
        .arith => |x| hasWindow(x.l.*) or hasWindow(x.r.*),
        .all, .any => |items| for (items) |i| {
            if (hasWindow(i)) break true;
        } else false,
        .func => |x| for (x.args) |i| {
            if (hasWindow(i)) break true;
        } else false,
        .not => |x| hasWindow(x.*),
        .is_null => |x| hasWindow(x.e.*),
        .in_list => |x| hasWindow(x.e.*),
        .between => |x| hasWindow(x.e.*),
        .optional => |x| hasWindow(x.e.*),
        else => false,
    };
}

fn noWindow(comptime items: []const Expr, comptime where: []const u8) void {
    for (items) |e| if (hasWindow(e)) @compileError("window functions are only allowed in select and orderBy, not in " ++ where);
}

pub fn compile(comptime spec: SelectSpec) Template {
    @setEvalBranchQuota(200_000);
    noWindow(spec.where, "where");
    noWindow(spec.having, "having");
    noWindow(spec.group_by, "groupBy");
    var c: Compiler = .{ .filters = spec.filters };
    c.push(spec.root_scope, spec.Entity);
    const via = if (spec.via) |rel| c.through(rel) else "";

    // 显式 join：先把所有表放进作用域（后面的列、条件都能引用），再渲每张表的 ON
    for (spec.joins, 0..) |j, i| {
        if (j.scope.len == 0 or j.scope[0] == '/') @compileError("a joined table needs its own name: refs.post.as(\"p\")");
        for (spec.joins[0..i]) |other| if (std.mem.eql(u8, other.scope, j.scope)) @compileError("table name '" ++ j.scope ++ "' is joined twice");
        c.push(j.scope, j.Entity);
    }
    var ons: []const []const Seg = &.{};
    for (spec.joins, 1..) |j, k| {
        if (j.on.len == 0) @compileError("join '" ++ j.scope ++ "' needs an ON condition");
        var before: [spec.joins.len + 1]usize = undefined;
        for (k..c.depth) |si| before[si] = c.scopes[si].joins.len;
        var on: []const Seg = &.{};
        for (j.on, 0..) |x, i| on = on ++ (if (i > 0) text(" AND ") else no_segs) ++ c.andItem(x);
        // 自己和后面的表的隐式 join 排在这个 ON 后面，ON 里用不了
        for (k..c.depth) |si| if (c.scopes[si].joins.len != before[si]) @compileError("the ON condition of join '" ++ j.scope ++
            "' navigates from '" ++ c.scopes[si].key ++ "', which is not joined yet; compare foreign keys instead");
        if (c.filters) if (softDeleteCond(j.Entity, c.scopes[k].alias)) |f| {
            on = on ++ text(" AND " ++ f);
        };
        ons = ons ++ &[_][]const Seg{on};
    }

    var cols: []const Seg = &.{};
    var names: []const []const u8 = &.{};
    if (spec.columns) |columns| {
        for (columns, 0..) |column, i| {
            if (i > 0) cols = cols ++ text(", ");
            cols = cols ++ c.expr(column.e) ++ text(" AS " ++ column.as);
            names = names ++ &[_][]const u8{column.as};
        }
    } else {
        for (@typeInfo(spec.Entity).@"struct".field_names, 0..) |f, i| {
            if (i > 0) cols = cols ++ text(", ");
            cols = cols ++ text(c.scopes[0].alias ++ "." ++ columnName(spec.Entity, f));
            names = names ++ &[_][]const u8{f};
        }
    }

    var items: []const Template.Item = &.{};
    for (spec.where) |w| {
        items = items ++ &[_]Template.Item{switch (w) {
            .optional => |o| .{ .when = o.when, .segs = c.andItem(o.e.*) },
            else => .{ .when = null, .segs = c.andItem(w) },
        }};
    }

    if (spec.filters) if (softDeleteCond(spec.Entity, c.scopes[0].alias)) |f| {
        items = items ++ &[_]Template.Item{.{ .when = null, .segs = text(f) }};
    };

    var tail: []const Seg = &.{};
    for (spec.group_by, 0..) |g, i| tail = tail ++ text(if (i == 0) " GROUP BY " else ", ") ++ c.expr(g);
    for (spec.having, 0..) |h, i| tail = tail ++ text(if (i == 0) " HAVING " else " AND ") ++ c.andItem(h);
    for (spec.order_by, 0..) |o, i| {
        tail = tail ++ text(if (i == 0) " ORDER BY " else ", ") ++ c.expr(o.e) ++ (if (o.desc) text(" DESC") else no_segs);
    }
    var tail_opt: []const Template.Item = &.{};
    for ([_]struct { []const u8, ?Expr }{ .{ " LIMIT ", spec.limit }, .{ " OFFSET ", spec.offset } }) |part| {
        const kw, const e = part;
        if (e) |x| switch (x) {
            .optional => |o| tail_opt = tail_opt ++ &[_]Template.Item{.{ .when = o.when, .segs = text(kw) ++ c.expr(o.e.*) }},
            else => tail = tail ++ text(kw) ++ c.expr(x),
        };
    }

    var joined: [spec.joins.len]Scope = undefined;
    for (0..spec.joins.len) |i| joined[spec.joins.len - 1 - i] = c.pop();
    const root = c.pop();
    var from: []const u8 = " FROM " ++ spec.Entity.table ++ " " ++ root.alias ++ via;
    for (root.joins) |j| from = from ++ j.sql;
    var from_segs: []const Seg = text(from);
    for (spec.joins, joined, ons) |j, sc, on| {
        from_segs = from_segs ++ text((if (j.kind == .inner) " INNER JOIN " else " LEFT JOIN ") ++ j.Entity.table ++ " " ++ sc.alias ++ " ON ") ++ on;
        for (sc.joins) |ij| from_segs = from_segs ++ text(ij.sql);
    }
    return .{
        .head = text("SELECT ") ++ cols ++ from_segs,
        .where = items,
        .tail = tail,
        .tail_opt = tail_opt,
        .srcs = spec.srcs,
        .columns = names,
    };
}

pub fn compileWrite(comptime spec: WriteSpec) Template {
    @setEvalBranchQuota(200_000);
    var c: Compiler = .{};
    c.push("", spec.Entity);
    const E = spec.Entity;
    const alias = c.scopes[0].alias;
    var head: []const Seg = &.{};
    switch (spec.kind) {
        .insert => {
            var cols: []const u8 = "";
            var vals: []const Seg = &.{};
            for (spec.set, 0..) |a, i| {
                cols = cols ++ (if (i > 0) ", " else "") ++ columnName(E, a.field);
                vals = vals ++ (if (i > 0) text(", ") else no_segs) ++ c.expr(a.e);
            }
            head = text("INSERT INTO " ++ E.table ++ " (" ++ cols ++ ") VALUES (") ++ vals ++ text(")");
            if (spec.conflict) |cf| {
                var s: []const u8 = " ON CONFLICT (";
                for (cf.keys, 0..) |k, i| s = s ++ (if (i > 0) ", " else "") ++ columnName(E, k);
                s = s ++ ")";
                if (cf.update) |fields| {
                    for (fields, 0..) |f, i| s = s ++ (if (i > 0) ", " else " DO UPDATE SET ") ++ columnName(E, f) ++ " = EXCLUDED." ++ columnName(E, f);
                } else s = s ++ " DO NOTHING";
                head = head ++ text(s);
            }
        },
        .update => {
            var sets: []const Seg = &.{};
            for (spec.set, 0..) |a, i| sets = sets ++ text((if (i > 0) ", " else "") ++ columnName(E, a.field) ++ " = ") ++ c.expr(a.e);
            head = text("UPDATE " ++ E.table ++ " AS " ++ alias ++ " SET ") ++ sets;
        },
        .delete => head = text("DELETE FROM " ++ E.table ++ " AS " ++ alias),
    }
    var items: []const Template.Item = &.{};
    for (spec.where) |w| {
        items = items ++ &[_]Template.Item{switch (w) {
            .optional => |o| .{ .when = o.when, .segs = c.andItem(o.e.*) },
            else => .{ .when = null, .segs = c.andItem(w) },
        }};
    }
    // 更新、删除里不允许多对一导航（要 JOIN，各库写法不一，同 easy-query-ts）；一对多的 any 可以
    if (c.scopes[0].joins.len > 0) @compileError("to-one navigations are not allowed in update / delete; use a to-many any() or compare the foreign key");
    var tail: []const Seg = &.{};
    for (spec.returning, 0..) |f, i| tail = tail ++ text((if (i == 0) " RETURNING " else ", ") ++ columnName(E, f));
    return .{ .head = head, .where = items, .tail = tail, .srcs = spec.srcs, .columns = spec.returning, .require_where = spec.kind != .insert };
}

/// 没有可选条件时，整条 SQL 在编译期就定了（参数按 PG 的 $n 编号）。
pub fn constant(comptime t: Template) ?[]const u8 {
    @setEvalBranchQuota(100_000);
    var s: []const u8 = "";
    var n: u32 = 0;
    for (t.where) |item| if (item.when != null) return null;
    if (t.tail_opt.len > 0) return null;
    s = s ++ segsConst(t.head, &n);
    for (t.where, 0..) |item, i| s = s ++ (if (i == 0) " WHERE " else " AND ") ++ segsConst(item.segs, &n);
    return s ++ segsConst(t.tail, &n);
}

fn segsConst(comptime segs: []const Seg, n: *u32) []const u8 {
    var s: []const u8 = "";
    for (segs) |seg| switch (seg) {
        .text => |x| s = s ++ x,
        .param => {
            n.* += 1;
            s = s ++ std.fmt.comptimePrint("${d}", .{n.*});
        },
    };
    return s;
}

// ───────── 运行期：拼 SQL、取参数 ─────────

/// 按字段路径取参数并转成 Value。返回类型固定是 Value：路径尽头可能是匿名字面量里的编译期字段（comptime_int），
/// 外层却是运行期的值，返回 comptime_int 会把整次调用拉到编译期。
fn valueAt(v: anytype, comptime path: []const []const u8) Value {
    if (path.len == 0) return toValue(v);
    // "?"：穿过可空值（可选条件本身是 null 时，它的参数也当 null，反正不会用到）
    if (comptime std.mem.eql(u8, path[0], "?")) return if (v) |x| valueAt(x, path[1..]) else .null;
    return valueAt(@field(v, path[0]), path[1..]);
}

fn presentAt(v: anytype, comptime path: []const []const u8) bool {
    if (path.len == 0) return v != null;
    if (comptime std.mem.eql(u8, path[0], "?")) return if (v) |x| presentAt(x, path[1..]) else false;
    return presentAt(@field(v, path[0]), path[1..]);
}

/// 按模板写出 SQL，参数（跳过的可选条件的参数不算）依次写进 `params`，返回参数个数。
pub fn render(comptime t: Template, args: anytype, w: *std.Io.Writer, params: []Value) !usize {
    var vals: [t.srcs.len]Value = undefined;
    inline for (t.srcs, 0..) |src, i| vals[i] = valueAt(args, src);
    var n: usize = 0;
    try writeSegs(t.head, &vals, w, params, &n);
    var first = true;
    inline for (t.where) |item| {
        const on = if (item.when) |cond| switch (cond) {
            .param => |p| vals[p] != .null,
            .present => |path| presentAt(args, path),
        } else true;
        if (on) {
            try w.writeAll(if (first) " WHERE " else " AND ");
            first = false;
            try writeSegs(item.segs, &vals, w, params, &n);
        }
    }
    // update / delete 的条件全被跳过：等于改全表，拒绝（同 easy-query-ts）
    if (t.require_where and first) return error.UnconditionalWrite;
    try writeSegs(t.tail, &vals, w, params, &n);
    inline for (t.tail_opt) |item| {
        const on = if (item.when) |cond| switch (cond) {
            .param => |p| vals[p] != .null,
            .present => |path| presentAt(args, path),
        } else true;
        if (on) try writeSegs(item.segs, &vals, w, params, &n);
    }
    return n;
}

fn writeSegs(comptime segs: []const Seg, vals: []const Value, w: *std.Io.Writer, params: []Value, n: *usize) !void {
    inline for (segs) |s| switch (s) {
        .text => |x| try w.writeAll(x),
        .param => |i| {
            params[n.*] = vals[i];
            n.* += 1;
            try w.print("${d}", .{n.*});
        },
    };
}

// ───────── 建表 ─────────

/// 建表语句（PG）：实验和实库校验用。非可空字段 NOT NULL；整数的 id 是自增主键（insert 不写它）；
/// `pub const unique = .{ .{ .name }, … };` 是唯一约束（upsert 的冲突列要有它）。
/// 正式的建表 / 迁移等主键、索引声明做了再说（docs/parity.md 第 13 节）。
pub fn createTable(comptime E: type) []const u8 {
    return comptime blk: {
        const info = @typeInfo(E).@"struct";
        var s: []const u8 = "CREATE TABLE " ++ E.table ++ " (";
        for (info.field_names, info.field_types, 0..) |f, T, i| {
            const key = std.mem.eql(u8, f, "id") and @typeInfo(T) == .int;
            s = s ++ (if (i > 0) ", " else "") ++ columnName(E, f) ++ " " ++ pgType(Unwrap(T)) ++
                (if (key) " GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY" else if (@typeInfo(T) == .optional) "" else " NOT NULL");
        }
        if (@hasDecl(E, "unique")) for (E.unique) |cols| {
            s = s ++ ", UNIQUE (";
            for (cols, 0..) |c, i| s = s ++ (if (i > 0) ", " else "") ++ columnName(E, @tagName(c));
            s = s ++ ")";
        };
        break :blk s ++ ")";
    };
}

fn pgType(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .int => |x| if (x.bits <= 16) "smallint" else if (x.bits <= 32) "integer" else "bigint",
        .float => |x| if (x.bits <= 32) "real" else "double precision",
        .bool => "boolean",
        .@"enum" => "text",
        else => if (isString(T)) "text" else @compileError("no PostgreSQL type for " ++ @typeName(T)),
    };
}

// ───────── 测试帮手 ─────────

/// 实库校验（zig build test-sql）：环境变量 BASALT_SQL_LOG 给了文件时，测试里渲染出的每句 SQL 记一行（`种类<TAB>SQL`），
/// check.zig 再拿到 PG 上逐句 PREPARE（检查语法、列名、类型，不执行）。种类：ddl（建表）、sql（要校验的语句）。
pub fn logSql(kind: []const u8, sql: []const u8) void {
    if (!builtin.is_test) return;
    writeLog(kind, sql) catch |err| std.debug.panic("BASALT_SQL_LOG: {t}", .{err});
}

var sql_log: ?std.Io.File = null;
var sql_log_opened = false;

fn writeLog(kind: []const u8, sql: []const u8) !void {
    const io = std.testing.io;
    if (!sql_log_opened) {
        sql_log_opened = true;
        const gpa = std.testing.allocator;
        const path = std.testing.environ.getAlloc(gpa, "BASALT_SQL_LOG") catch |err| switch (err) {
            error.EnvironmentVariableMissing => return,
            else => return err,
        };
        defer gpa.free(path);
        sql_log = try std.Io.Dir.cwd().createFile(io, path, .{});
    }
    const f = sql_log orelse return;
    try f.writeStreamingAll(io, kind);
    try f.writeStreamingAll(io, "\t");
    try f.writeStreamingAll(io, sql);
    try f.writeStreamingAll(io, "\n");
}

/// 假执行器：按顺序给出预先定好的结果，记下执行过的 SQL。执行器只要求 `query(sql, params) ![]const []const Value`。
pub const FakeDb = struct {
    responses: []const []const []const Value,
    sqls: [8][]const u8 = undefined,
    params: [8][]const Value = undefined,
    count: usize = 0,
    arena: std.mem.Allocator,

    pub fn query(db: *FakeDb, sql: []const u8, params: []const Value) ![]const []const Value {
        logSql("sql", sql);
        db.sqls[db.count] = try db.arena.dupe(u8, sql);
        db.params[db.count] = try db.arena.dupe(Value, params);
        db.count += 1;
        return db.responses[db.count - 1];
    }
};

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

pub fn indexOf(comptime names: []const []const u8, comptime name: []const u8) usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    @compileError("no result column '" ++ name ++ "'");
}

pub fn expectSql(q: anytype, expected: []const u8, expected_params: []const Value) !void {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var params: [64]Value = undefined;
    const n = try q.render(&w, &params);
    logSql("sql", w.buffered());
    try std.testing.expectEqualStrings(expected, w.buffered());
    try std.testing.expectEqualDeep(expected_params, params[0..n]);
}
