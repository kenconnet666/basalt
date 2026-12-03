//! 前端 E（第二版）：链式调用 + 属性式导航，贴近 easy-query-ts。
//!
//!     const u = chain.ref(User);
//!     const p = u.posts.it;                                  // 一对多的元素：代替 easy-query-ts 里的 p => …
//!     const rows = try chain.from(User)
//!         .where(.{
//!             u.name.like("ts%"),
//!             if (form.min_age) |a| u.age.ge(a) else null,  // null 就不加这一条：代替 cond && expr
//!             u.company.city.eq("Hangzhou"),                // 多对一：隐式 LEFT JOIN
//!             u.posts.any(.{p.score.gt(10)}),                // 一对多：EXISTS
//!             chain.or_(.{ u.age.isNull(), u.age.lt(18) }),
//!         })
//!         .orderBy(.{ u.created_at.desc(), u.id })
//!         .select(.{
//!             .id = u.id,
//!             .company = u.company.name,                     // ?[]const u8（外键可空）
//!             .post_count = u.posts.count(),
//!             .posts = u.posts.orderBy(.{p.score.desc()}).toList(.{ .title = p.title }),  // 第二条查询，拼成对象树
//!         })
//!         .toList(db, arena);
//!
//!     chain.update(User).set(.{ .age = u.age.plus(1) }).where(.{u.id.eq(id)})
//!
//! 表引用是编译期按实体生成的结构体：每列一个字段（Col），每个多对一关系一个字段（下一层的表引用），
//! 每个一对多关系一个字段（Many，带 any / count / where / orderBy / toList，元素是 `it`）。引用的路径在类型里，
//! 所以条件的结构编译期已知，和前几种前端一样降到 orm.zig 的 IR。导航互相引用会无穷展开，
//! 所以最多展开 `max_depth` 层（层数决定生成多少类型，编译耗时见 docs/dsl.md）。

const std = @import("std");
const orm = @import("orm.zig");

/// 属性式导航最多展开几层
pub const max_depth = 3;

pub fn ref(comptime E: type) Ref(E, "", "", max_depth, false) {
    return .{};
}

/// 一张表的引用（作用域 + 多对一路径）。nullable：路径上有可空的外键，取出来的列都可能是 NULL。
pub fn Ref(comptime E: type, comptime scope: []const u8, comptime path: []const u8, comptime depth: u8, comptime nullable: bool) type {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(E).@"struct";
    const rels: []const [:0]const u8 = if (depth > 0 and @hasDecl(E, "relations")) @typeInfo(@TypeOf(E.relations)).@"struct".field_names else &.{};
    const n = info.field_names.len + rels.len;
    var names: [n][]const u8 = undefined;
    var types: [n]type = undefined;
    var attrs: [n]std.lang.Type.Struct.FieldAttributes = undefined;
    for (info.field_names, info.field_types, 0..) |name, T, i| {
        names[i] = name;
        types[i] = Col(scope, path, name, T, nullable);
    }
    for (rels, info.field_names.len..) |rn, i| {
        if (@hasField(E, rn)) @compileError(@typeName(E) ++ ": relation '" ++ rn ++ "' has the same name as a column");
        const rel: orm.Relation = @field(E.relations, rn);
        names[i] = rn;
        types[i] = switch (rel.kind) {
            .one => Ref(rel.Target, scope, orm.joinPath(path, rn), depth - 1, nullable or @typeInfo(@FieldType(E, rel.from)) == .optional),
            .many => Many(E, rel.Target, scope, path, rn, depth - 1),
        };
    }
    for (&attrs, types) |*a, T| a.* = .{ .default_value_ptr = &defaultOf(T) };
    return @Struct(.auto, null, &names, &types, &attrs);
}

fn defaultOf(comptime T: type) T {
    return if (@hasDecl(T, "empty")) T.empty else .{};
}

/// 一列。比较得到条件，算术得到新的操作数，asc / desc 得到排序项。
/// nullable：路径上有可空的外键，取出来的值可能是 NULL（T 和它分开传：ZLS 显示得出 T）。
pub fn Col(comptime scope: []const u8, comptime path: []const u8, comptime field: []const u8, comptime T: type, comptime nullable: bool) type {
    return struct {
        const Self = @This();
        pub const ColType = if (nullable) orm.Nullable(T) else T;
        pub const what = (if (path.len == 0) "" else path ++ ".") ++ field;

        pub fn operand(comptime _: []const []const u8, comptime _: *orm.Lower) orm.Expr {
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
        pub const in = Ops(Self).in;
        pub const isNull = Ops(Self).isNull;
        pub const isNotNull = Ops(Self).isNotNull;
        pub const plus = Ops(Self).plus;
        pub const minus = Ops(Self).minus;
        pub const asc = Ops(Self).asc;
        pub const desc = Ops(Self).desc;
    };
}

/// 列、算术、聚合共用的运算（Zig 没有 mixin，用「声明 = 函数」挂到各自的类型上，方法调用照样可用）。
fn Ops(comptime L: type) type {
    return struct {
        pub fn eq(self: L, v: anytype) Cmp(.eq, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ne(self: L, v: anytype) Cmp(.ne, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn lt(self: L, v: anytype) Cmp(.lt, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn le(self: L, v: anytype) Cmp(.le, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn gt(self: L, v: anytype) Cmp(.gt, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn ge(self: L, v: anytype) Cmp(.ge, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn like(self: L, v: anytype) Cmp(.like, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn startsWith(self: L, v: anytype) Cmp(.starts_with, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn in(self: L, vs: anytype) In(L, @TypeOf(vs)) {
            return .{ .l = self, .r = vs };
        }
        pub fn isNull(self: L) Cmp(.eq, L, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn isNotNull(self: L) Cmp(.ne, L, @TypeOf(null)) {
            return .{ .l = self, .r = null };
        }
        pub fn plus(self: L, v: anytype) Arith(.add, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn minus(self: L, v: anytype) Arith(.sub, L, Norm(@TypeOf(v))) {
            return .{ .l = self, .r = v };
        }
        pub fn asc(self: L) OrderItem(L, false) {
            return .{ .l = self };
        }
        pub fn desc(self: L) OrderItem(L, true) {
            return .{ .l = self };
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
            if (op == .like or op == .starts_with) orm.checkText(L.ColType, L.what) else orm.checkOperand(L.ColType, R, L.what);
            return orm.cmp(op, lhs, lw.param(deeper(src, &.{"r"})));
        }
    };
}

pub fn In(comptime L: type, comptime R: type) type {
    return struct {
        l: L,
        r: R,

        pub fn lower(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            var items: []const orm.Expr = &.{};
            for (@typeInfo(R).@"struct".field_names) |i| {
                orm.checkOperand(L.ColType, Norm(@FieldType(R, i)), L.what ++ " in");
                items = items ++ &[_]orm.Expr{lw.param(deeper(src, &.{ "r", i }))};
            }
            return .{ .in_list = .{ .e = orm.box(orm.Expr, L.operand(deeper(src, &.{"l"}), lw)), .items = items } };
        }
    };
}

pub fn Arith(comptime op: orm.ArithOp, comptime L: type, comptime R: type) type {
    return struct {
        l: L,
        r: R,

        const Self = @This();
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

        pub const eq = Ops(Self).eq;
        pub const gt = Ops(Self).gt;
        pub const ge = Ops(Self).ge;
        pub const lt = Ops(Self).lt;
        pub const le = Ops(Self).le;
        pub const plus = Ops(Self).plus;
        pub const minus = Ops(Self).minus;
        pub const asc = Ops(Self).asc;
        pub const desc = Ops(Self).desc;
    };
}

pub fn OrderItem(comptime L: type, comptime is_desc: bool) type {
    return struct {
        l: L,

        pub fn order(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Order {
            return .{ .e = L.operand(deeper(src, &.{"l"}), lw), .desc = is_desc };
        }
    };
}

/// 一对多导航。`it` 是子表的元素（easy-query-ts 里 lambda 的参数），where / orderBy 记在导航上，
/// 再接 any / none / count（相关子查询）或 toList（select 里的对象树，第二条查询）。
pub fn Many(comptime Owner: type, comptime Target: type, comptime scope: []const u8, comptime p: []const u8, comptime name: []const u8, comptime depth: u8) type {
    return ManyOf(Owner, Target, scope, p, name, Ref(Target, innerScope(scope, p, name), "", depth, false));
}

/// 一对多导航，元素的引用类型由调用方给：编译期展开的 Ref，或代码生成的引用（refgen.zig）
pub fn ManyOf(comptime Owner: type, comptime Target: type, comptime scope: []const u8, comptime p: []const u8, comptime name: []const u8, comptime It: type) type {
    return ManyQ(Owner, Target, scope, p, name, It, Empty, Empty);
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
) type {
    return struct {
        it: It = .{},
        w: W,
        o: O,

        const Self = @This();
        pub const empty: Self = .{ .w = .{}, .o = .{} };
        pub const Element = Target;
        pub const relation: orm.Relation = orm.relationOf(orm.EntityAt(Owner, ""), name).?;
        pub const inner = innerScope(scope, p, name);
        pub const outer_scope = scope;
        pub const outer_path = p;
        pub const Where = W;
        pub const Order = O;

        pub fn where(self: Self, conds: anytype) ManyQ(Owner, Target, scope, p, name, It, struct { W, @TypeOf(conds) }, O) {
            return .{ .w = .{ self.w, conds }, .o = self.o };
        }

        pub fn orderBy(self: Self, items: anytype) ManyQ(Owner, Target, scope, p, name, It, W, @TypeOf(items)) {
            return .{ .w = self.w, .o = items };
        }

        pub fn any(self: Self, conds: anytype) Exists(Self, @TypeOf(conds), false) {
            return .{ .m = self, .conds = conds };
        }

        pub fn none(self: Self, conds: anytype) Exists(Self, @TypeOf(conds), true) {
            return .{ .m = self, .conds = conds };
        }

        pub fn count(self: Self) Count(Self) {
            return .{ .m = self };
        }

        pub fn toList(self: Self, shape: anytype) Include(Self, @TypeOf(shape)) {
            return .{ .m = self, .shape = shape };
        }

        /// 相关子查询：本导航上 where 的条件（src 是这个导航的值在 args 里的路径）
        pub fn sub(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Sub {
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

pub fn Count(comptime M: type) type {
    return struct {
        m: M,

        const Self = @This();
        pub const ColType = i64;
        pub const what = M.inner ++ ".count()";

        pub fn operand(comptime src: []const []const u8, comptime lw: *orm.Lower) orm.Expr {
            return .{ .count = orm.box(orm.Sub, M.sub(deeper(src, &.{"m"}), lw)) };
        }

        pub const eq = Ops(Self).eq;
        pub const gt = Ops(Self).gt;
        pub const ge = Ops(Self).ge;
        pub const lt = Ops(Self).lt;
        pub const asc = Ops(Self).asc;
        pub const desc = Ops(Self).desc;
    };
}

/// select 里的 `u.posts.toList(形状)`：第二条查询按父键取回子项，拼成对象树。
pub fn Include(comptime M: type, comptime S: type) type {
    return struct {
        m: M,
        shape: S,
        pub const Nav = M;
        pub const Shape = S;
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
            const e = lowerOne(o.child, deeper(src, &.{"?"}), lw);
            return .{ .optional = .{ .when = .{ .present = src }, .e = orm.box(orm.Expr, e) } };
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

const IncludeInfo = struct { field: []const u8, Inc: type, Child: type, src: []const []const u8, key_as: []const u8 };
const Shape = struct { columns: []const orm.Column, includes: []const IncludeInfo };

/// `select(T, 映射)`：结果行是调用方声明的类型 T（具名的 DTO，或就地写的 `struct {…}`），ZLS 看得见、能补全。
/// T 的每个字段：映射里给了就用映射的（列、表达式、count、toList），没给就取根表里同名的列（同 easy-query 的 selectAutoInclude）；
/// 都没有、映射里多了 T 没有的字段、类型对不上（包括可能为 NULL 却声明成非可空），都是编译错误。
/// toList 的元素类型取自 T 里那个字段（`[]const PostCard`），子映射按同样的规则核对。
fn lowerDto(comptime T: type, comptime M: type, comptime Root: type, comptime scope: []const u8, comptime src: []const []const u8, comptime lw: *orm.Lower) Shape {
    const tname = @typeName(T);
    for (@typeInfo(M).@"struct".field_names) |name| {
        if (!@hasField(T, name)) @compileError(tname ++ " has no field '" ++ name ++ "' (it is in the select mapping)");
    }
    var cols: []const orm.Column = &.{};
    var incs: []const IncludeInfo = &.{};
    const info = @typeInfo(T).@"struct";
    for (info.field_names, info.field_types) |name, FT| {
        const what = tname ++ "." ++ name;
        const s = deeper(src, &.{name});
        if (@hasField(M, name)) {
            const F = @FieldType(M, name);
            if (@typeInfo(F) == .@"struct" and @hasDecl(F, "Shape")) {
                const p = @typeInfo(FT);
                if (p != .pointer or p.pointer.size != .slice) @compileError(what ++ " gets a toList(...); declare it as []const SomeView");
                const Nav = F.Nav;
                const key_as = "__k_" ++ name;
                cols = cols ++ &[_]orm.Column{.{ .e = orm.col(Nav.outer_scope, Nav.outer_path, Nav.relation.from), .as = key_as }};
                incs = incs ++ &[_]IncludeInfo{.{ .field = name, .Inc = F, .Child = p.pointer.child, .src = s, .key_as = key_as }};
            } else if (isOperand(F)) {
                checkField(FT, F.ColType, what);
                cols = cols ++ &[_]orm.Column{.{ .e = F.operand(s, lw), .as = name }};
            } else @compileError(what ++ ": the mapping value must be a column, an expression, a count() or a toList(...)");
        } else if (@hasField(Root, name)) {
            checkField(FT, @FieldType(Root, name), what);
            cols = cols ++ &[_]orm.Column{.{ .e = orm.col(scope, "", name), .as = name }};
        } else @compileError(what ++ " is not in the select mapping and " ++ @typeName(Root) ++ " has no column with that name");
    }
    return .{ .columns = cols, .includes = incs };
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
fn childPlan(comptime inc: IncludeInfo) struct { spec: orm.SelectSpec, includes: []const IncludeInfo } {
    const M = inc.Inc.Nav;
    var lw: orm.Lower = .{};
    const shape = lowerDto(inc.Child, inc.Inc.Shape, M.Element, M.inner, deeper(inc.src, &.{"shape"}), &lw);
    const key = orm.col(M.inner, "", M.relation.to);
    const where = &[_]orm.Expr{orm.cmp(.eq_any, key, lw.param(&.{"__keys"}))} ++ lowerAll(M.Where, deeper(inc.src, &.{ "m", "w" }), &lw);
    return .{ .spec = .{
        .Entity = M.Element,
        .root_scope = M.inner,
        .columns = shape.columns ++ &[_]orm.Column{.{ .e = key, .as = "__parent" }},
        .where = where,
        .order_by = lowerOrder(M.Order, deeper(inc.src, &.{ "m", "o" }), &lw),
        .srcs = lw.srcs,
    }, .includes = shape.includes };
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

pub fn from(comptime E: type) Query(E, E, Empty, Empty, void, void) {
    return .{ .w = .{}, .o = .{}, .m = {}, .lim = {} };
}

/// 查询构建器：每一步返回新的类型，条件、排序、映射的结构在类型里，值（参数）在字段里。
/// 不可变：`const base = from(User).where(…)` 以后可以分别接不同的 select / limit。
/// R 是结果行：没写 select 时是实体本身，写了是 select 给的类型。它直接是类型参数（不是编译期算出来的），
/// ZLS 顺着 `toList` 的返回类型就能补全结果的字段。
pub fn Query(comptime E: type, comptime R: type, comptime W: type, comptime O: type, comptime M: type, comptime L: type) type {
    return struct {
        w: W,
        o: O,
        m: M,
        lim: L,

        const Self = @This();
        pub const Row = R;
        const plan = blk: {
            var lw: orm.Lower = .{};
            var spec: orm.SelectSpec = .{ .Entity = E };
            spec.where = lowerAll(W, &.{"w"}, &lw);
            spec.order_by = lowerOrder(O, &.{"o"}, &lw);
            var includes: []const IncludeInfo = &.{};
            if (M != void) {
                const shape = lowerDto(R, M, E, "", &.{"m"}, &lw);
                spec.columns = shape.columns;
                includes = shape.includes;
            }
            if (L != void) spec.limit = lw.param(&.{"lim"});
            spec.srcs = lw.srcs;
            break :blk .{ .spec = spec, .includes = includes };
        };
        pub const template = orm.compile(plan.spec);

        pub fn where(self: Self, conds: anytype) Query(E, R, struct { W, @TypeOf(conds) }, O, M, L) {
            return .{ .w = .{ self.w, conds }, .o = self.o, .m = self.m, .lim = self.lim };
        }

        pub fn orderBy(self: Self, items: anytype) Query(E, R, W, @TypeOf(items), M, L) {
            return .{ .w = self.w, .o = items, .m = self.m, .lim = self.lim };
        }

        /// 结果行是 T：映射里写不同名、表达式、导航、count、toList 的字段，和根表同名的列可以不写
        pub fn select(self: Self, comptime T: type, mapping: anytype) Query(E, T, W, O, @TypeOf(mapping), L) {
            return .{ .w = self.w, .o = self.o, .m = mapping, .lim = self.lim };
        }

        pub fn limit(self: Self, n: u32) Query(E, R, W, O, M, u32) {
            return .{ .w = self.w, .o = self.o, .m = self.m, .lim = n };
        }

        /// 只渲染主查询（测试、日志用）
        pub fn render(self: Self, w: *std.Io.Writer, params: []orm.Value) !usize {
            return orm.render(template, self, w, params);
        }

        /// 执行：主查询一条，每个 toList 再一条（按父键批量取，不是每行一条）。结果和字符串都在 arena 里。
        pub fn toList(self: Self, db: anytype, arena: std.mem.Allocator) ![]R {
            return (try load(R, template, plan.includes, self, self, db, arena)).items;
        }
    };
}

fn Loaded(comptime Row: type) type {
    return struct { items: []Row, rows: []const []const orm.Value };
}

fn load(comptime Row: type, comptime t: orm.Template, comptime incs: []const IncludeInfo, root: anytype, args: anytype, db: anytype, arena: std.mem.Allocator) !Loaded(Row) {
    var sql: std.Io.Writer.Allocating = .init(arena);
    var params: [64]orm.Value = undefined;
    const n = try orm.render(t, args, &sql.writer, &params);
    const rows = try db.query(sql.written(), params[0..n]);
    const items = try arena.alloc(Row, rows.len);
    for (rows, items) |row, *item| item.* = try decode(Row, t.columns, incs, row);
    inline for (incs) |inc| {
        const key_at = comptime orm.indexOf(t.columns, inc.key_as);
        var keys: std.ArrayList(orm.Value) = .empty;
        for (rows) |row| if (!contains(keys.items, row[key_at])) try keys.append(arena, row[key_at]);
        const child = comptime childPlan(inc);
        const ct = comptime orm.compile(child.spec);
        const Child = inc.Child;
        const loaded = try load(Child, ct, child.includes, root, withKeys(root, keys.items), db, arena);
        const parent_at = comptime orm.indexOf(ct.columns, "__parent");
        for (rows, items) |row, *item| {
            var list: std.ArrayList(Child) = .empty;
            for (loaded.rows, loaded.items) |cr, c| if (std.meta.eql(cr[parent_at], row[key_at])) try list.append(arena, c);
            @field(item, inc.field) = list.items;
        }
    }
    return .{ .items = items, .rows = rows };
}

fn contains(list: []const orm.Value, v: orm.Value) bool {
    for (list) |x| if (std.meta.eql(x, v)) return true;
    return false;
}

fn decode(comptime Row: type, comptime columns: []const []const u8, comptime incs: []const IncludeInfo, row: []const orm.Value) !Row {
    var out: Row = undefined;
    const info = @typeInfo(Row).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (comptime isIncluded(incs, name)) {
            @field(out, name) = &.{};
        } else {
            @field(out, name) = try orm.fromValue(T, row[comptime orm.indexOf(columns, name)]);
        }
    }
    return out;
}

fn isIncluded(comptime incs: []const IncludeInfo, comptime name: []const u8) bool {
    for (incs) |inc| if (std.mem.eql(u8, inc.field, name)) return true;
    return false;
}

// ───────── 写入 ─────────

/// set / values 的一项：普通值是参数，操作数（`u.age.plus(1)`）是表达式。列名、类型写错都是编译错误。
fn assigns(comptime E: type, comptime V: type, comptime src: []const []const u8, comptime lw: *orm.Lower) []const orm.WriteSpec.Assign {
    var out: []const orm.WriteSpec.Assign = &.{};
    for (@typeInfo(V).@"struct".field_names) |f| {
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

pub fn insert(comptime E: type) Insert(E, struct {}) {
    return .{ .v = .{} };
}

pub fn Insert(comptime E: type, comptime V: type) type {
    return struct {
        v: V,
        const Self = @This();

        pub fn values(_: Self, v: anytype) Insert(E, @TypeOf(v)) {
            return .{ .v = v };
        }

        pub const template = blk: {
            var lw: orm.Lower = .{};
            const set = assigns(E, V, &.{"v"}, &lw);
            break :blk orm.compileWrite(.{ .kind = .insert, .Entity = E, .set = set, .returning = if (@hasField(E, "id")) &.{"id"} else &.{}, .srcs = lw.srcs });
        };

        pub fn render(self: Self, w: *std.Io.Writer, params: []orm.Value) !usize {
            return orm.render(template, self, w, params);
        }
    };
}

pub fn update(comptime E: type) Update(E, struct {}, Empty) {
    return .{ .v = .{}, .w = .{} };
}

pub fn Update(comptime E: type, comptime V: type, comptime W: type) type {
    return struct {
        v: V,
        w: W,
        const Self = @This();

        pub fn set(self: Self, v: anytype) Update(E, @TypeOf(v), W) {
            return .{ .v = v, .w = self.w };
        }

        pub fn where(self: Self, conds: anytype) Update(E, V, struct { W, @TypeOf(conds) }) {
            return .{ .v = self.v, .w = .{ self.w, conds } };
        }

        pub const template = blk: {
            var lw: orm.Lower = .{};
            const set_ = assigns(E, V, &.{"v"}, &lw);
            break :blk orm.compileWrite(.{ .kind = .update, .Entity = E, .set = set_, .where = lowerAll(W, &.{"w"}, &lw), .srcs = lw.srcs });
        };

        pub fn render(self: Self, w: *std.Io.Writer, params: []orm.Value) !usize {
            return orm.render(template, self, w, params);
        }
    };
}

pub fn delete(comptime E: type) Delete(E, Empty) {
    return .{ .w = .{} };
}

pub fn Delete(comptime E: type, comptime W: type) type {
    return struct {
        w: W,
        const Self = @This();

        pub fn where(self: Self, conds: anytype) Delete(E, struct { W, @TypeOf(conds) }) {
            return .{ .w = .{ self.w, conds } };
        }

        pub const template = blk: {
            var lw: orm.Lower = .{};
            break :blk orm.compileWrite(.{ .kind = .delete, .Entity = E, .where = lowerAll(W, &.{"w"}, &lw), .srcs = lw.srcs });
        };

        pub fn render(self: Self, w: *std.Io.Writer, params: []orm.Value) !usize {
            return orm.render(template, self, w, params);
        }
    };
}

// ───────── 测试 ─────────

const schema = @import("schema.zig");
const User = schema.User;
const expectSql = orm.expectSql;

test "链式：和前几种前端同一条查询，得到同一句 SQL" {
    const u = ref(User);
    const p = u.posts.it;
    const q = from(User).where(.{
        u.company.city.eq("Hangzhou"),
        u.company.name.startsWith("Acme"),
        u.posts.any(.{ p.score.gt(10), p.comments.any(.{p.comments.it.body.like("%orm%")}) }),
        or_(.{ u.age.isNull(), .{ u.age.lt(18), u.company_id.isNotNull() } }),
    });
    try expectSql(q, "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE t1.city = $1 AND t1.name LIKE $2 || '%'" ++
        " AND EXISTS (SELECT 1 FROM t_post t2 WHERE t2.user_id = t0.id AND t2.score > $3" ++
        " AND EXISTS (SELECT 1 FROM t_comment t3 WHERE t3.post_id = t2.id AND t3.content LIKE $4))" ++
        " AND (t0.age IS NULL OR (t0.age < $5 AND t0.company_id IS NOT NULL))", &.{
        .{ .text = "Hangzhou" }, .{ .text = "Acme" }, .{ .int = 10 }, .{ .text = "%orm%" }, .{ .int = 18 },
    });
}

test "链式：代码生成的引用（导航是方法）写同一条查询，得到同一句 SQL" {
    const refs = @import("refs.zig");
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
        " WHERE t1.city = $1 AND t1.name LIKE $2 || '%'" ++
        " AND EXISTS (SELECT 1 FROM t_post t2 WHERE t2.user_id = t0.id AND t2.score > $3" ++
        " AND EXISTS (SELECT 1 FROM t_comment t3 WHERE t3.post_id = t2.id AND t3.content LIKE $4))" ++
        " AND (t0.age IS NULL OR (t0.age < $5 AND t0.company_id IS NOT NULL))", &.{
        .{ .text = "Hangzhou" }, .{ .text = "Acme" }, .{ .int = 10 }, .{ .text = "%orm%" }, .{ .int = 18 },
    });
    // 不限层数：第四层照样能点
    const deep = from(schema.Comment).where(.{refs.comment.post().user().company().city.eq("Hangzhou")});
    try expectSql(deep, "SELECT t0.id, t0.post_id, t0.content FROM t_comment t0 LEFT JOIN t_post t1 ON t1.id = t0.post_id" ++
        " LEFT JOIN t_user t2 ON t2.id = t1.user_id LEFT JOIN t_company t3 ON t3.id = t2.company_id WHERE t3.city = $1", &.{.{ .text = "Hangzhou" }});
}

test "链式：if … else null 的条件在运行期决定留不留，多次 where 叠加、排序、分页" {
    const u = ref(User);
    const Form = struct { name: ?[]const u8 = null, min_age: ?i32 = null };
    const head = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0";
    const cases = [_]struct { Form, []const u8, []const orm.Value }{
        .{ .{ .min_age = 30 }, head ++ " WHERE t0.age >= $1 AND t0.company_id IS NOT NULL ORDER BY t0.created_at DESC, t0.id LIMIT $2", &.{ .{ .int = 30 }, .{ .int = 20 } } },
        .{ .{ .name = "li" }, head ++ " WHERE t0.name LIKE $1 AND t0.company_id IS NOT NULL ORDER BY t0.created_at DESC, t0.id LIMIT $2", &.{ .{ .text = "li" }, .{ .int = 20 } } },
        .{ .{}, head ++ " WHERE t0.company_id IS NOT NULL ORDER BY t0.created_at DESC, t0.id LIMIT $1", &.{.{ .int = 20 }} },
    };
    for (cases) |c| {
        const form, const sql, const params = c;
        const q = from(User)
            .where(.{
                if (form.name) |s| u.name.like(s) else null,
                if (form.min_age) |a| u.age.ge(a) else null,
            })
            .where(.{u.company_id.isNotNull()})
            .orderBy(.{ u.created_at.desc(), u.id })
            .limit(20);
        try expectSql(q, sql, params);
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
    const u = @import("refs.zig").user;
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

    var db: orm.FakeDb = .{ .arena = arena, .responses = &.{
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

test "链式：写入（insert / update 带算术 / delete），条件全被跳过的 update 拒绝执行" {
    const u = ref(User);
    try expectSql(insert(User).values(.{ .name = "ann", .age = @as(i32, 30), .created_at = @as(i64, 1) }),
        "INSERT INTO t_user (name, age, created_at) VALUES ($1, $2, $3) RETURNING id", &.{ .{ .text = "ann" }, .{ .int = 30 }, .{ .int = 1 } });
    try expectSql(update(User).set(.{ .name = "bob", .age = u.age.plus(1) }).where(.{u.id.eq(7)}),
        "UPDATE t_user AS t0 SET name = $1, age = (t0.age + $2) WHERE t0.id = $3", &.{ .{ .text = "bob" }, .{ .int = 1 }, .{ .int = 7 } });
    try expectSql(delete(User).where(.{u.posts.none(.{})}),
        "DELETE FROM t_user AS t0 WHERE NOT EXISTS (SELECT 1 FROM t_post t1 WHERE t1.user_id = t0.id)", &.{});

    const id: ?i64 = null;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var params: [4]orm.Value = undefined;
    try std.testing.expectError(error.UnconditionalWrite, update(User).set(.{ .name = "x" }).where(.{if (id) |v| u.id.eq(v) else null}).render(&w, &params));
}
