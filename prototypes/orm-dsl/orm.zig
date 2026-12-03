//! ORM DSL 实验的公共部分：实体反射、IR、隐式 join 的规划、SQL 模板和 PG 渲染。
//! 几种前端（literal / proxy / text / dto）都降到这里的 IR，规划和渲染只有一份。
//!
//! 分工：
//! - 编译期：前端把条件的「结构」降成 IR（列、运算、子查询），参数只记「从调用方的 args 里怎么取」；
//!   `compile` 规划别名和隐式 join，把 IR 渲成一串片段（文字 + 参数位）。
//! - 运行期：按片段拼出 SQL、取出参数值；顶层的可选条件（参数为 null 就整条跳过）在这里决定留不留。
//!   没有可选条件时整条 SQL 在编译期就是常量（`constant`）。

const std = @import("std");

// ───────── 实体元数据 ─────────

pub const RelKind = enum { one, many };

/// 关系：本实体的 `from` 列 = 目标实体的 `to` 列（字段名）。
pub const Relation = struct {
    kind: RelKind,
    Target: type,
    from: []const u8,
    to: []const u8,
};

/// 多对一 / 一对一：本实体的 from 列引用目标的 to 列。
pub fn one(comptime Target: type, comptime from: @EnumLiteral(), comptime to: @EnumLiteral()) Relation {
    return .{ .kind = .one, .Target = Target, .from = @tagName(from), .to = @tagName(to) };
}

/// 一对多：目标的 to 列引用本实体的 from 列。
pub fn many(comptime Target: type, comptime from: @EnumLiteral(), comptime to: @EnumLiteral()) Relation {
    return .{ .kind = .many, .Target = Target, .from = @tagName(from), .to = @tagName(to) };
}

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

pub fn checkText(comptime ColT: type, comptime what: []const u8) void {
    if (!isString(Unwrap(ColT))) @compileError(what ++ ": LIKE needs a text column, got " ++ @typeName(ColT));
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
            .like, .starts_with => " LIKE ",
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
    in_list: struct { e: *const Expr, items: []const Expr },
    exists: struct { sub: *const Sub, negated: bool },
    count: *const Sub,
    /// 参数 `when_param` 为 null 时整条跳过；只能出现在顶层 AND 里
    optional: struct { when_param: u16, e: *const Expr },
};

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

pub const SelectSpec = struct {
    Entity: type,
    /// null = 实体的全部列
    columns: ?[]const Column = null,
    /// 顶层 AND
    where: []const Expr = &.{},
    order_by: []const Order = &.{},
    limit: ?Expr = null,
    srcs: []const []const []const u8 = &.{},
};

// ───────── 编译期：规划和渲染成片段 ─────────

pub const Seg = union(enum) { text: []const u8, param: u16 };

pub const Template = struct {
    head: []const Seg,
    where: []const Item,
    tail: []const Seg,
    srcs: []const []const []const u8,
    /// 结果列（AS 后面的名字），解码时按它对字段
    columns: []const []const u8,

    pub const Item = struct { when_param: ?u16, segs: []const Seg };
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
};

const Compiler = struct {
    next_alias: u32 = 0,
    scopes: [8]Scope = undefined,
    depth: usize = 0,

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
        const sql = " LEFT JOIN " ++ rel.Target.table ++ " " ++ alias ++ " ON " ++ alias ++ "." ++
            columnName(rel.Target, rel.to) ++ " = " ++ parent_alias ++ "." ++ columnName(PE, rel.from);
        c.scopes[si].joins = c.scopes[si].joins ++ &[_]JoinInfo{.{ .path = path, .alias = alias, .sql = sql }};
        return alias;
    }

    fn colSql(c: *Compiler, comptime r: ColRef) []const u8 {
        const si = c.findScope(r.scope);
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
                .eq_any => c.expr(x.l.*) ++ text(" = ANY(") ++ c.expr(x.r.*) ++ text(")"),
                else => c.expr(x.l.*) ++ text(x.op.sql()) ++ c.expr(x.r.*),
            },
            .all => |items| c.list(items, " AND ", .any),
            .any => |items| c.list(items, " OR ", .all),
            .not => |x| text("NOT (") ++ c.expr(x.*) ++ text(")"),
            .is_null => |x| c.expr(x.e.*) ++ text(if (x.negated) " IS NOT NULL" else " IS NULL"),
            .in_list => |x| blk: {
                var s: []const Seg = c.expr(x.e.*) ++ text(" IN (");
                for (x.items, 0..) |item, i| s = s ++ (if (i > 0) text(", ") else no_segs) ++ c.expr(item);
                break :blk s ++ text(")");
            },
            .exists => |x| text(if (x.negated) "NOT EXISTS (" else "EXISTS (") ++ c.sub(x.sub.*, "SELECT 1") ++ text(")"),
            .count => |s| text("(") ++ c.sub(s.*, "SELECT COUNT(*)") ++ text(")"),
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

    fn sub(c: *Compiler, comptime s: Sub, comptime select: []const u8) []const Seg {
        const oi = c.findScope(s.outer_scope);
        const outer_alias = c.pathAlias(oi, s.outer_path);
        const OE = EntityAt(c.scopes[oi].Entity, s.outer_path);
        const rel = relationOf(OE, s.relation) orelse @compileError(@typeName(OE) ++ " has no relation '" ++ s.relation ++ "'");
        if (rel.kind != .many) @compileError("'" ++ s.relation ++ "' is a to-one relation; compare its columns directly");
        c.push(s.scope, rel.Target);
        const inner_alias = c.scopes[c.depth - 1].alias;
        var cond: []const Seg = text(inner_alias ++ "." ++ columnName(rel.Target, rel.to) ++ " = " ++ outer_alias ++ "." ++ columnName(OE, rel.from));
        for (s.cond) |x| cond = cond ++ text(" AND ") ++ c.andItem(x);
        const sc = c.pop();
        var head: []const u8 = select ++ " FROM " ++ rel.Target.table ++ " " ++ sc.alias;
        for (sc.joins) |j| head = head ++ j.sql;
        return text(head ++ " WHERE ") ++ cond;
    }
};

pub fn compile(comptime spec: SelectSpec) Template {
    @setEvalBranchQuota(200_000);
    var c: Compiler = .{};
    c.push("", spec.Entity);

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
            .optional => |o| .{ .when_param = o.when_param, .segs = c.andItem(o.e.*) },
            else => .{ .when_param = null, .segs = c.andItem(w) },
        }};
    }

    var tail: []const Seg = &.{};
    for (spec.order_by, 0..) |o, i| {
        tail = tail ++ text(if (i == 0) " ORDER BY " else ", ") ++ c.expr(o.e) ++ (if (o.desc) text(" DESC") else no_segs);
    }
    if (spec.limit) |n| tail = tail ++ text(" LIMIT ") ++ c.expr(n);

    const root = c.pop();
    var from: []const u8 = " FROM " ++ spec.Entity.table ++ " " ++ root.alias;
    for (root.joins) |j| from = from ++ j.sql;
    return .{
        .head = text("SELECT ") ++ cols ++ text(from),
        .where = items,
        .tail = tail,
        .srcs = spec.srcs,
        .columns = names,
    };
}

/// 没有可选条件时，整条 SQL 在编译期就定了（参数按 PG 的 $n 编号）。
pub fn constant(comptime t: Template) ?[]const u8 {
    @setEvalBranchQuota(100_000);
    var s: []const u8 = "";
    var n: u32 = 0;
    for (t.where) |item| if (item.when_param != null) return null;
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
    return if (path.len == 0) toValue(v) else valueAt(@field(v, path[0]), path[1..]);
}

/// 按模板写出 SQL，参数（跳过的可选条件的参数不算）依次写进 `params`，返回参数个数。
pub fn render(comptime t: Template, args: anytype, w: *std.Io.Writer, params: []Value) !usize {
    var vals: [t.srcs.len]Value = undefined;
    inline for (t.srcs, 0..) |src, i| vals[i] = valueAt(args, src);
    var n: usize = 0;
    try writeSegs(t.head, &vals, w, params, &n);
    var first = true;
    inline for (t.where) |item| {
        const on = if (item.when_param) |p| vals[p] != .null else true;
        if (on) {
            try w.writeAll(if (first) " WHERE " else " AND ");
            first = false;
            try writeSegs(item.segs, &vals, w, params, &n);
        }
    }
    try writeSegs(t.tail, &vals, w, params, &n);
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

// ───────── 测试帮手 ─────────

pub fn expectSql(q: anytype, expected: []const u8, expected_params: []const Value) !void {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var params: [64]Value = undefined;
    const n = try q.render(&w, &params);
    try std.testing.expectEqualStrings(expected, w.buffered());
    try std.testing.expectEqualDeep(expected_params, params[0..n]);
}
