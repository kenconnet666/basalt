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
pub const LocalDateTime = types.LocalDateTime;
pub const Time = types.Time;
pub const Bytes = types.Bytes;
pub const Uuid = types.Uuid;
pub const Array = types.Array;
/// 列加密（AES / SM4、可分段搜索、密钥表），见 crypto.zig
pub const crypto = @import("crypto.zig");
pub const Encrypted = crypto.Encrypted;
/// 建表、同步、迁移、由库生成实体，见 ddl.zig
pub const ddl = @import("ddl.zig");
/// 执行器的包装：观察、只读、读写分离，见 exec.zig
pub const executors = @import("exec.zig");
pub const observe = executors.observe;
pub const readOnly = executors.readOnly;
pub const replicated = executors.replicated;
pub const mapTables = executors.mapTables;
pub const inSchema = executors.inSchema;
pub const ExecEvent = executors.ExecEvent;

// ───────── 实体声明 ─────────

pub const RelKind = enum { one, many };

/// 关系（实体的 `relations` 里的一项）。普通的关系按列对上：本实体的 from 列 = 目标的 to 列（字段名，复合外键是几列）；
/// 多对多经中间表：本实体.from = 中间表.through_from，中间表.through_to = 目标.to（from / to 没写时是两边的主键）。
/// 另外几种：任意条件（manyOn / oneOn）、经几段导航的直达关系（path / pathOne）、对多里按顺序取一条（oneOfMany）。
/// 选项（`.with(.{…})`）：固定的条件 where、一定有 required（INNER JOIN，导航的列不可空）、关掉目标表的过滤条件 without。
pub const Relation = struct {
    kind: RelKind,
    Target: type,
    from: []const []const u8 = &.{},
    to: []const []const u8 = &.{},
    Through: type = void,
    through_from: []const []const u8 = &.{},
    through_to: []const []const u8 = &.{},
    /// 任意条件：列的作用域是 owner_scope（本实体）和 self_scope（目标）
    on: ?Expr = null,
    /// 直达关系经过的导航：从本实体开始的关系名
    path: []const []const u8 = &.{},
    /// oneOfMany：本实体上的对多关系 base 里，按 order 排、where 过滤后的第一条
    pick: ?Pick = null,
    /// 固定的条件（目标表的列，作用域 self_scope）：对多的子项只算满足的，对一的写进 JOIN 的 ON
    where: ?Expr = null,
    required: bool = false,
    /// 目标表上关掉的过滤条件（已删除的机构也显示：`.without = .{.soft_delete}`）
    filters: Filters = .{},

    pub const Pick = struct { base: []const u8, order: []const Order, where: ?Expr = null };

    /// 关系的选项：`orm.many(Post, .id, .user_id).with(.{ .where = .{refs.post_self.amount.gt("100")} })`、
    /// `orm.one(Org, .org_id, .id).with(.{ .required = true })`、`.with(.{ .without = .{.soft_delete} })`
    pub fn with(comptime r: Relation, comptime opts: anytype) Relation {
        var out = r;
        const what = @typeName(r.Target) ++ " relation";
        for (@typeInfo(@TypeOf(opts)).@"struct".field_names) |f| {
            if (std.mem.eql(u8, f, "where")) {
                const e = ruleExpr(what ++ " where", opts.where, false) orelse continue;
                out.where = if (out.where) |w| allOf(&.{ w, e }) else e;
            } else if (std.mem.eql(u8, f, "required")) {
                if (r.kind != .one) @compileError(what ++ ": required only applies to to-one relations");
                out.required = opts.required;
            } else if (std.mem.eql(u8, f, "without")) {
                for (opts.without) |x| out.filters = out.filters.off(x);
            } else @compileError(what ++ ": unknown option '" ++ f ++ "' (where / required / without)");
        }
        return out;
    }
};

/// 多对一 / 一对一：本实体的 from 列引用目标的 to 列；复合外键写元组 `orm.one(Member, .{ .tenant_id, .member_id }, .{ .tenant_id, .id })`。
pub fn one(comptime Target: type, comptime from: anytype, comptime to: anytype) Relation {
    return keyed(.one, Target, from, to);
}

/// 一对多：目标的 to 列引用本实体的 from 列（复合外键同 one）。
pub fn many(comptime Target: type, comptime from: anytype, comptime to: anytype) Relation {
    return keyed(.many, Target, from, to);
}

fn keyed(comptime kind: RelKind, comptime Target: type, comptime from: anytype, comptime to: anytype) Relation {
    const f = nameList(from);
    const t = nameList(to);
    if (f.len != t.len) @compileError(@typeName(Target) ++ " relation: the columns of from and to must match in number");
    if (f.len == 0) @compileError(@typeName(Target) ++ " relation: from / to need at least one column");
    for (t) |c| if (!@hasField(Target, c)) @compileError(@typeName(Target) ++ " has no column '" ++ c ++ "'");
    return .{ .kind = kind, .Target = Target, .from = f, .to = t };
}

/// `.a` 或 `.{ .a, .b }` → 名字列表
fn nameList(comptime v: anytype) []const []const u8 {
    if (@TypeOf(v) == @EnumLiteral()) return &.{@tagName(v)};
    var out: []const []const u8 = &.{};
    for (v) |x| out = out ++ &[_][]const u8{@tagName(x)};
    return out;
}

/// 多对多：`orm.manyToMany(Role, .{ .through = UserRole, .through_from = .user_id, .through_to = .role_id })`，
/// from / to 没写时是本实体、目标的主键。写法和一对多一样（any / count / toList），规划时多 JOIN 一次中间表。
pub fn manyToMany(comptime Target: type, comptime opts: anytype) Relation {
    const O = @TypeOf(opts);
    const tf = nameList(opts.through_from);
    const tt = nameList(opts.through_to);
    for (tf ++ tt) |c| if (!@hasField(opts.through, c)) @compileError(@typeName(opts.through) ++ " has no column '" ++ c ++ "'");
    const to: []const []const u8 = if (@hasField(O, "to")) nameList(opts.to) else primaryKey(Target);
    if (to.len == 0) @compileError(@typeName(Target) ++ " many-to-many relation needs from / to or a primary key");
    if (to.len != tt.len) @compileError(@typeName(Target) ++ " many-to-many relation: through_to and to must match in number");
    return .{
        .kind = .many,
        .Target = Target,
        // 没写 from：Meta 里换成本实体的主键（这里还不知道本实体）
        .from = if (@hasField(O, "from")) nameList(opts.from) else &.{},
        .to = to,
        .Through = opts.through,
        .through_from = tf,
        .through_to = tt,
    };
}

/// 任意条件的一对多：`orm.manyOn(Post, .{ refs.post_self.user_id.eq(refs.user_owner.id), refs.post_self.amount.gt("100") })`。
/// `xxx_self` 是目标表、`xxx_owner` 是本实体（refgen 生成）；条件里的常量变成 SQL 字面量。
/// 逗号分隔的列、路径左匹配这类按列对不上的关系用它（对应 easy-query 的 many2many2、dotcolumn、pathcolumn）
pub fn manyOn(comptime Target: type, comptime conds: anytype) Relation {
    return .{ .kind = .many, .Target = Target, .on = ruleExpr(@typeName(Target) ++ " relation condition", conds, true) orelse @compileError("manyOn needs a condition") };
}

/// 任意条件的多对一（同 manyOn）
pub fn oneOn(comptime Target: type, comptime conds: anytype) Relation {
    return .{ .kind = .one, .Target = Target, .on = ruleExpr(@typeName(Target) ++ " relation condition", conds, true) orelse @compileError("oneOn needs a condition") };
}

/// 经几段导航的对多直达关系：`orm.pathMany(Post, .{ .users, .posts })`；经几条路径到同一个目标只算一次
/// （对应 easy-query 的 directMapping、easy-query-ts 的 r.path）
pub fn pathMany(comptime Target: type, comptime legs: anytype) Relation {
    return .{ .kind = .many, .Target = Target, .path = nameList(legs) };
}

/// 经几段多对一的直达关系：`orm.pathOne(Company, .{ .user, .company })`，等同于一段段访问导航（共用同样的 JOIN）
pub fn pathOne(comptime Target: type, comptime legs: anytype) Relation {
    return .{ .kind = .one, .Target = Target, .path = nameList(legs) };
}

/// 对多导航里取一条当对一用：`orm.oneOfMany(Post, .posts, .{ .order = .{refs.post_self.id.desc()}, .where = .{…} })`。
/// where 在取之前过滤；排序相同时按目标的主键定下一条。规划成 ROW_NUMBER() 的派生表 LEFT JOIN，不把父行乘出几倍
pub fn oneOfMany(comptime Target: type, comptime base: @EnumLiteral(), comptime opts: anytype) Relation {
    const what = @typeName(Target) ++ " oneOfMany";
    if (!@hasField(@TypeOf(opts), "order")) @compileError(what ++ " needs .order");
    var lw: Lower = .{};
    var order: []const Order = &.{};
    for (@typeInfo(@TypeOf(opts.order)).@"struct".field_names) |i| {
        const F = @FieldType(@TypeOf(opts.order), i);
        order = order ++ &[_]Order{if (@hasDecl(F, "order")) F.order(&.{i}, &lw) else if (@hasDecl(F, "operand")) .{ .e = F.operand(&.{i}, &lw) } else @compileError(what ++ ": .order items must be columns, .asc() or .desc()")};
    }
    if (lw.srcs.len > 0) @compileError(what ++ ": .order must not carry values");
    const where = if (@hasField(@TypeOf(opts), "where")) ruleExpr(what ++ " where", opts.where, false) else null;
    return .{ .kind = .one, .Target = Target, .pick = .{ .base = @tagName(base), .order = order, .where = where } };
}

/// 对一的关系可能取不到（导航出来的列可空）：外键可空、任意条件、经过的导航可能断、取一条、固定条件；required 的不会
pub fn relNullable(comptime E: type, comptime r: Relation) bool {
    if (r.required) return false;
    if (r.on != null or r.pick != null or r.where != null) return true;
    if (r.path.len > 0) {
        var cur = E;
        for (r.path) |leg| {
            const lr = relationOf(cur, leg).?;
            if (relNullable(cur, lr)) return true;
            cur = lr.Target;
        }
        return false;
    }
    for (r.from) |f| if (@typeInfo(@FieldType(E, f)) == .optional) return true;
    return false;
}

/// 列引用里的这个路径指第二条查询、分组 join 里 JOIN 进来的那张表：多对多的中间表，任意条件 / 直达关系时本实体的表
pub const through_path = "^";

/// 列名：默认就是字段名（Zig 字段本来就是 snake_case），`column_names` 里可以改。
/// 值对象里的列写成 `address__city`（见 embedded），列名是前缀加子字段名。
pub fn columnName(comptime E: type, comptime field: []const u8) []const u8 {
    return embeddedColumn(E, field, "");
}

fn embeddedColumn(comptime T: type, comptime field: []const u8, comptime prefix: []const u8) []const u8 {
    if (@hasField(T, field)) {
        if (isEmbedded(T, field)) @compileError(@typeName(T) ++ "." ++ field ++ " is an embedded value object, not a column; use one of its fields");
        if (@hasDecl(T, "column_names") and @hasField(@TypeOf(T.column_names), field)) return @field(T.column_names, field);
        return prefix ++ field;
    }
    const i = std.mem.find(u8, field, "__") orelse @compileError(@typeName(T) ++ " has no column '" ++ field ++ "'");
    const head = field[0..i];
    if (!@hasField(T, head) or !isEmbedded(T, head)) @compileError(@typeName(T) ++ " has no column '" ++ field ++ "'");
    return embeddedColumn(@FieldType(T, head), field[i + 2 ..], embedPrefix(T, head, prefix));
}

// ───────── 值对象（embedded） ─────────
//
// 实体上 `pub const embedded = .{ .address = .{}, .geo = .{ .prefix = "geo_" } };`：这些字段是结构体，它的每个字段是表里的一列
// （默认列名 `address_city`，结构体里可以再声明 embedded 和 column_names）。元数据、生成的引用里展开成 `address__city`，
// 结果里照嵌套对象的规则拼回结构体。

/// 值对象的选项：prefix 换掉默认的「外层前缀 + 字段名 + _」
pub const EmbedOpts = struct { prefix: ?[]const u8 = null };

pub fn isEmbedded(comptime T: type, comptime f: []const u8) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "embedded") and @hasField(@TypeOf(T.embedded), f);
}

fn embedPrefix(comptime T: type, comptime f: []const u8, comptime outer: []const u8) []const u8 {
    // 声明里的选项是匿名结构体（`.{}`、`.{ .prefix = "geo_" }`），逐项读
    const o = @field(T.embedded, f);
    for (@typeInfo(@TypeOf(o)).@"struct".field_names) |n| {
        if (!@hasField(EmbedOpts, n)) @compileError(@typeName(T) ++ ".embedded." ++ f ++ ": unknown option '" ++ n ++ "' (prefix)");
    }
    return if (@hasField(@TypeOf(o), "prefix")) o.prefix else outer ++ f ++ "_";
}

/// 实体的列（字段名，值对象展开成 `address__city`）
pub fn columnFields(comptime E: type) []const []const u8 {
    comptime return flattenFields(E, "", true);
}

fn flattenFields(comptime T: type, comptime pre: []const u8, comptime top: bool) []const []const u8 {
    var out: []const []const u8 = &.{};
    if (@hasDecl(T, "embedded")) for (@typeInfo(@TypeOf(T.embedded)).@"struct".field_names) |f| {
        if (!@hasField(T, f)) @compileError(@typeName(T) ++ ".embedded: no field '" ++ f ++ "'");
        const S = @FieldType(T, f);
        if (@typeInfo(S) != .@"struct" or types.isCustom(S)) @compileError(@typeName(T) ++ ".embedded: '" ++ f ++ "' must be a (non-optional) struct whose fields are the columns");
        if (top and contains(primaryKey(T), f)) @compileError(@typeName(T) ++ ": the primary key column cannot be inside an embedded value object ('" ++ f ++ "')");
        if (@hasDecl(S, "primary_key")) @compileError(@typeName(T) ++ ": the primary key column cannot be inside an embedded value object ('" ++ f ++ "')");
    };
    for (@typeInfo(T).@"struct".field_names) |f| {
        if (isEmbedded(T, f)) out = out ++ flattenFields(@FieldType(T, f), pre ++ f ++ "__", false) else out = out ++ &[_][]const u8{pre ++ f};
    }
    return out;
}

/// 一列（可以是值对象里的 `address__city`）的 Zig 类型
pub fn ColumnType(comptime T: type, comptime name: []const u8) type {
    if (@hasField(T, name)) return @FieldType(T, name);
    const i = std.mem.find(u8, name, "__") orelse @compileError(@typeName(T) ++ " has no column '" ++ name ++ "'");
    const head = name[0..i];
    if (!@hasField(T, head) or !isEmbedded(T, head)) @compileError(@typeName(T) ++ " has no column '" ++ name ++ "'");
    return ColumnType(@FieldType(T, head), name[i + 2 ..]);
}

pub fn hasColumn(comptime T: type, comptime name: []const u8) bool {
    if (@hasField(T, name)) return !isEmbedded(T, name);
    const i = std.mem.find(u8, name, "__") orelse return false;
    return @hasField(T, name[0..i]) and isEmbedded(T, name[0..i]) and hasColumn(@FieldType(T, name[0..i]), name[i + 2 ..]);
}

/// 按列的字段名取值：没有这个字段时按 `__` 拆开往值对象里走
pub inline fn fieldAt(v: anytype, comptime name: []const u8) FieldAt(@TypeOf(v), name) {
    if (comptime @hasField(Deref(@TypeOf(v)), name)) return @field(v, name);
    const i = comptime std.mem.find(u8, name, "__").?;
    return fieldAt(@field(v, name[0..i]), name[i + 2 ..]);
}

// ───────── 多态实体（variants） ─────────
//
// 一张表存几种子类型：实体还是普通的结构体（共有的列、判别列、各子类型的列，不是每种都有的要可空），
// 再声明 `pub const variants = orm.variants(.kind, PaymentRow);`，PaymentRow 是自己写的 `union(PayKind) { card: Card, wechat: Wechat }`
// （成员名是判别列的枚举成员，类型是这种子类型的行：用到的列、在这种里不可空的写非可空）。
// 查询的 `toVariants` 按判别列收窄成联合，`variant(.card)` 只要一种；插入用 `orm.fromVariant(E, 行)` 得到整行。

pub const VariantSpec = struct { tag: []const u8, Row: type };

/// `pub const variants = orm.variants(.kind, PaymentRow);`
pub fn variants(comptime tag: @EnumLiteral(), comptime Row: type) VariantSpec {
    if (@typeInfo(Row) != .@"union" or @typeInfo(Row).@"union".tag_type == null) @compileError("orm.variants: give a union(enum) whose members are the variants' row types");
    return .{ .tag = @tagName(tag), .Row = Row };
}

/// 按判别列收窄的行（实体上 variants 的联合）
pub fn VariantRow(comptime E: type) type {
    return variantsOf(E).Row;
}

/// 子类型的名字（variant(.card) 的参数）
pub fn VariantTag(comptime E: type) type {
    return @typeInfo(variantsOf(E).Row).@"union".tag_type.?;
}

fn variantsOf(comptime E: type) VariantSpec {
    comptime {
        if (!@hasDecl(E, "variants")) @compileError(@typeName(E) ++ " declares no variants; add `pub const variants = orm.variants(.kind, Row);`");
        const v: VariantSpec = E.variants;
        checkVariants(E, v);
        return v;
    }
}

fn checkVariants(comptime E: type, comptime v: VariantSpec) void {
    const what = @typeName(E) ++ ".variants";
    if (!@hasField(E, v.tag)) @compileError(what ++ ": no tag column '" ++ v.tag ++ "'");
    const Tag = @FieldType(E, v.tag);
    if (@typeInfo(Tag) != .@"enum") @compileError(what ++ ": the tag column '" ++ v.tag ++ "' must be a (non-null) enum");
    const U = @typeInfo(v.Row).@"union";
    for (U.field_names) |n| if (!@hasField(Tag, n)) @compileError(what ++ ": variant '" ++ n ++ "' is not a member of " ++ @typeName(Tag));
    for (@typeInfo(Tag).@"enum".field_names) |n| if (!@hasField(v.Row, n)) @compileError(what ++ ": " ++ @typeName(v.Row) ++ " has no variant '" ++ n ++ "'");
    for (U.field_names, U.field_types) |n, V| for (@typeInfo(V).@"struct".field_names) |f| {
        if (std.mem.eql(u8, f, v.tag)) @compileError(what ++ ": variant '" ++ n ++ "' must not have the tag column '" ++ f ++ "' (the union's tag is it)");
        if (!@hasField(E, f)) @compileError(what ++ ": variant '" ++ n ++ "' has field '" ++ f ++ "', which is not a column of " ++ @typeName(E));
        const C = @FieldType(E, f);
        const F = @FieldType(V, f);
        if (C != F and !(@typeInfo(C) == .optional and @typeInfo(C).optional.child == F)) @compileError(what ++ ": variant '" ++ n ++ "'." ++ f ++ " is " ++ @typeName(F) ++ " but the column is " ++ @typeName(C));
    };
    // 不是每种子类型都有的列：别的子类型的行里是 NULL，要可空
    for (@typeInfo(E).@"struct".field_names) |f| {
        if (std.mem.eql(u8, f, v.tag)) continue;
        const in_all = for (U.field_types) |V| {
            if (!@hasField(V, f)) break false;
        } else true;
        if (!in_all and @typeInfo(@FieldType(E, f)) != .optional) @compileError(what ++ ": column '" ++ f ++ "' is not in every variant, so it must be nullable");
    }
}

/// 一行 → 按判别列收窄的联合；这种子类型要的列是 NULL 时 error.InvalidVariant
pub fn toVariant(comptime E: type, row: E) error{InvalidVariant}!VariantRow(E) {
    const v = comptime variantsOf(E);
    switch (@field(row, v.tag)) {
        inline else => |t| {
            const V = @FieldType(v.Row, @tagName(t));
            var out: V = undefined;
            inline for (@typeInfo(V).@"struct".field_names) |f| {
                const x = @field(row, f);
                @field(out, f) = if (@TypeOf(x) == @FieldType(V, f)) x else (x orelse return error.InvalidVariant);
            }
            return @unionInit(v.Row, @tagName(t), out);
        },
    }
}

/// 联合 → 表里的一行（别的子类型的列是 null）：insert 用
pub fn fromVariant(comptime E: type, row: VariantRow(E)) E {
    const v = comptime variantsOf(E);
    var out: E = undefined;
    inline for (@typeInfo(E).@"struct".field_names) |f| {
        if (comptime @typeInfo(@FieldType(E, f)) == .optional) @field(out, f) = null;
    }
    switch (row) {
        inline else => |x, t| {
            @field(out, v.tag) = @field(@FieldType(E, v.tag), @tagName(t));
            inline for (@typeInfo(@TypeOf(x)).@"struct".field_names) |f| @field(out, f) = @field(x, f);
        },
    }
    return out;
}

/// 指向结构体的指针看它指向的类型（@field 会自己解引用）
fn Deref(comptime T: type) type {
    return if (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one) @typeInfo(T).pointer.child else T;
}

/// fieldAt 的类型（可空的嵌套对象先拆开：表格的键只要它的类型来解析文字）
pub fn FieldAt(comptime T: type, comptime name: []const u8) type {
    const U = Deref(Unwrap(T));
    if (@hasField(U, name)) return @FieldType(U, name);
    const i = std.mem.find(u8, name, "__") orelse @compileError(@typeName(U) ++ " has no field '" ++ name ++ "'");
    return FieldAt(@FieldType(U, name[0..i]), name[i + 2 ..]);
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
        if (pk.len == 1 and (@typeInfo(@FieldType(E, pk[0])) == .int or isBrand(@FieldType(E, pk[0])))) return pk;
        return &.{};
    }
}

/// 库里生成的列：自增（generated）和库里算的（db_generated），传整个实体时不写
pub fn isGenerated(comptime E: type, comptime field: []const u8) bool {
    return contains(generatedFields(E), field) or (@hasDecl(E, "db_generated") and @hasField(@TypeOf(E.db_generated), field));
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

/// `on_insert` / `on_update` / `on_delete` 里由库算的值（受信任的 SQL）：`orm.raw("'T-' || floor(random() * 1000)")`
pub fn raw(comptime sql_text: []const u8) Fill {
    return .{ .sql = sql_text };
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

/// 几段关系名 → 路径
pub fn joinAll(comptime legs: []const []const u8) []const u8 {
    var out: []const u8 = "";
    for (legs) |l| out = joinPath(out, l);
    return out;
}

/// 沿多对一路径走到的实体。
pub fn EntityAt(comptime E: type, comptime p: []const u8) type {
    if (p.len == 0) return E;
    const dot = std.mem.findScalar(u8, p, '.');
    const head = if (dot) |d| p[0..d] else p;
    const rest = if (dot) |d| p[d + 1 ..] else "";
    const rel = relationOf(E, head) orelse @compileError(@typeName(E) ++ " has no relation '" ++ head ++ "'");
    if (rel.kind == .one and rel.path.len > 0) return EntityAt(EntityAt(E, joinAll(rel.path)), rest);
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
    /// 表名；派生实体是它当 CTE 时的名字
    name: []const u8,
    /// 派生实体（`pub const derived = "名字";`）：没有表，行来自子查询（asTable / union_）或 CTE（with）
    derived: bool = false,
    /// 实体的类型名（报错用）
    entity: []const u8,
    fields: []const Field,
    relations: []const Rel,
    /// 主键的列名（任意条件 / 直达关系的第二条查询按它取父键、oneOfMany 按它定下一条）
    key: []const []const u8 = &.{},
    /// 软删除列：这张表出现的地方都加「没删」的条件，delete 改写成把它设成「删了」
    soft_delete: ?SoftDelete = null,
    /// 租户列：值取执行器上下文里同名（字段名）的字段
    tenant: ?Field = null,
    /// 乐观锁的版本列；version_rule 不是 null 时初值和下一个版本由实体上的函数给（否则 0 和加一）
    version: ?Field = null,
    version_rule: ?VersionRule = null,
    on_insert: []const Auto = &.{},
    on_update: []const Auto = &.{},
    /// 软删除时一并写的列（删除人这类）
    on_delete: []const Auto = &.{},
    /// 只在插入时写的列（字段名）：update 的 set 里写它是编译错误，按主键整行更新不写它
    insert_only: []const []const u8 = &.{},
    /// 数据权限（实体上的 `data_scope`）：按语句种类的条件，列的作用域是 self_scope
    data_scope: ?DataScope = null,

    /// 按语句种类的条件，null 是这种语句不加（如只给改、删加的条件：`.select = .{}`）；
    /// opt_in：默认不加，语句或执行器上 `use(.data_scope)` 才加
    pub const DataScope = struct { select: ?Expr, update: ?Expr, delete: ?Expr, opt_in: bool = false };
    pub const VersionRule = struct { initial: Fill, next: Fill };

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

/// pg_type：PG 里这一列的类型（批量写入把文字数组转成它）。
/// read / write：列值在 SQL 里的转换（实体上的 `sql_convert`），是 `{}` 前后的两段：读列的地方写成 `read[0] 列 read[1]`，
/// 写入的值写成 `write[0] 值 write[1]`
pub const Field = struct {
    name: []const u8,
    column: []const u8,
    pg_type: []const u8 = "",
    read: ?[2][]const u8 = null,
    write: ?[2][]const u8 = null,
};

/// 软删除列和它的写法：可空整数列写删除时间（Unix 毫秒）、可空时刻列写当前时刻（没删是 NULL），布尔列写 TRUE（没删是 FALSE）
pub const SoftDelete = struct {
    field: []const u8,
    column: []const u8,
    mark: enum { millis, timestamp, flag },
};

/// 写入时自动填的一列
pub const Auto = struct { field: []const u8, column: []const u8, value: Fill };

/// 关系的元数据（列都是列名）。怎么对上，按优先顺序：legs（直达关系，一段段走）、on（任意条件）、
/// through（多对多：本表.from = 中间表.through_from，中间表.through_to = 目标.to）、否则本表的 from 列 = 目标表的 to 列。
/// pick（oneOfMany）的 from / to 是它取自的对多关系的；where、required、filters 见 Relation。
pub const Rel = struct {
    name: []const u8,
    kind: RelKind,
    target: *const Table,
    /// 声明关系的表
    owner: *const Table,
    from: []const []const u8 = &.{},
    to: []const []const u8 = &.{},
    through: ?*const Table = null,
    through_from: []const []const u8 = &.{},
    through_to: []const []const u8 = &.{},
    on: ?Expr = null,
    legs: []const []const u8 = &.{},
    pick: ?Pick = null,
    where: ?Expr = null,
    required: bool = false,
    filters: Filters = .{},

    pub const Pick = struct { order: []const Order, where: ?Expr };

    /// 第二条查询、分组 join 里要 JOIN 的那张表（列引用的路径是 through_path）：多对多是中间表，
    /// 任意条件 / 直达关系是本表（父键取本表的主键），普通的关系不用
    pub fn via(r: *const Rel) enum { none, through, owner } {
        if (r.legs.len > 0 or r.on != null) return .owner;
        return if (r.through != null) .through else .none;
    }
};

/// 派生实体：实体模块里声明的结构体，带 `pub const derived = "名字";`。它没有表，是子查询（`q.asTable()`、`union_`）
/// 或 CTE（`with(q)`，名字就是 CTE 的名字）的行；refgen 照样给它生成列的引用，列名就是字段名
pub fn isDerived(comptime E: type) bool {
    return @typeInfo(E) == .@"struct" and @hasDecl(E, "derived");
}

/// 实体的元数据（每个实体一份）。
pub fn tableOf(comptime E: type) *const Table {
    return &Meta(E).table;
}

/// 实体 E 的关系 name 的元数据。
pub fn relMeta(comptime E: type, comptime name: []const u8) *const Rel {
    return comptime tableOf(E).relation(name) orelse @compileError(@typeName(E) ++ " has no relation '" ++ name ++ "'");
}

/// 实体上的 `sql_convert`：`.{ .phone = .{ .read = "convert_from(decode({}, 'hex'), 'UTF8')", .write = "encode(convert_to({}, 'UTF8'), 'hex')" } }`，
/// 模板里恰好一个 `{}`（列或值），只写一边也行
fn sqlConvert(comptime E: type, comptime f: []const u8, comptime which: []const u8) ?[2][]const u8 {
    if (!@hasDecl(E, "sql_convert") or !@hasField(@TypeOf(E.sql_convert), f)) return null;
    const c = @field(E.sql_convert, f);
    for (@typeInfo(@TypeOf(c)).@"struct".field_names) |n| {
        if (!std.mem.eql(u8, n, "read") and !std.mem.eql(u8, n, "write")) @compileError(@typeName(E) ++ ".sql_convert." ++ f ++ ": unknown option '" ++ n ++ "' (read, write)");
    }
    if (!@hasField(@TypeOf(c), which)) return null;
    const s: []const u8 = @field(c, which);
    const what = @typeName(E) ++ ".sql_convert." ++ f ++ "." ++ which;
    const i = std.mem.find(u8, s, "{}") orelse @compileError(what ++ ": the template needs one {} for the " ++ (if (std.mem.eql(u8, which, "read")) "column" else "value"));
    if (std.mem.find(u8, s[i + 2 ..], "{}") != null) @compileError(what ++ ": the template has more than one {}");
    return .{ s[0..i], s[i + 2 ..] };
}

/// 计算属性：实体上 `pub const computed = struct { pub fn label(u: anytype) @TypeOf(…) { return …; } };`，
/// 生成的引用上是同名的方法（`u.label()`），像一列一样用。名字不能和列、导航重名
fn checkComputed(comptime E: type) void {
    if (!@hasDecl(E, "computed")) return;
    for (@typeInfo(E.computed).@"struct".decl_names) |n| {
        if (@hasField(E, n)) @compileError(@typeName(E) ++ ".computed." ++ n ++ " has the same name as a column");
        if (relationOf(E, n) != null) @compileError(@typeName(E) ++ ".computed." ++ n ++ " has the same name as a navigation");
    }
}

fn Meta(comptime E: type) type {
    return struct {
        const field_names = blk: {
            checkComputed(E);
            if (isDerived(E)) for ([_][]const u8{ "table", "relations", "soft_delete", "tenant", "data_scope", "optimistic_lock", "on_insert", "on_update" }) |d| {
                if (@hasDecl(E, d)) @compileError(@typeName(E) ++ " is a derived entity (rows of a subquery / CTE); it cannot declare `" ++ d ++ "`");
            };
            break :blk columnFields(E);
        };
        // pathOne 不进元数据：生成的引用把它写成一段段的多对一路径，和手写的导航共用 JOIN
        const rel_names = blk: {
            if (!@hasDecl(E, "relations")) break :blk &[_][]const u8{};
            var out: []const []const u8 = &.{};
            for (@typeInfo(@TypeOf(E.relations)).@"struct".field_names) |n| {
                const r: Relation = @field(E.relations, n);
                checkRelation(E, n, r);
                if (!(r.kind == .one and r.path.len > 0)) out = out ++ &[_][]const u8{n};
            }
            break :blk out;
        };
        const fields: [field_names.len]Field = blk: {
            var out: [field_names.len]Field = undefined;
            if (@hasDecl(E, "sql_convert")) for (@typeInfo(@TypeOf(E.sql_convert)).@"struct".field_names) |n| {
                if (!@hasField(E, n)) @compileError(@typeName(E) ++ ".sql_convert: no field '" ++ n ++ "'");
            };
            for (field_names, &out) |f, *o| o.* = .{
                .name = f,
                .column = columnName(E, f),
                .pg_type = types.columnType(Unwrap(ColumnType(E, f)), "postgres"),
                .read = sqlConvert(E, f, "read"),
                .write = sqlConvert(E, f, "write"),
            };
            break :blk out;
        };
        const key = columnNames(E, primaryKey(E));
        const rels: [rel_names.len]Rel = blk: {
            var out: [rel_names.len]Rel = undefined;
            for (rel_names, &out) |n, *o| o.* = relMetaOf(E, n, @field(E.relations, n));
            break :blk out;
        };
        const table: Table = .{
            .name = if (isDerived(E)) E.derived else E.table,
            .derived = isDerived(E),
            .entity = @typeName(E),
            .fields = &fields,
            .relations = &rels,
            .key = key,
            .soft_delete = if (@hasDecl(E, "soft_delete")) softDelete(E) else null,
            .tenant = if (@hasDecl(E, "tenant")) fieldMeta(E, E.tenant, "tenant") else null,
            .version = if (@hasDecl(E, "optimistic_lock")) versionMeta(E) else null,
            .version_rule = if (@hasDecl(E, "optimistic_lock")) versionRule(E) else null,
            .on_insert = autoFills(E, "on_insert"),
            .on_update = autoFills(E, "on_update"),
            .on_delete = autoFills(E, "on_delete"),
            .insert_only = if (@hasDecl(E, "insert_only")) fieldList(E, E.insert_only, "insert_only") else &.{},
            .data_scope = if (@hasDecl(E, "data_scope")) dataScopeOf(E) else null,
        };
    };
}

fn columnNames(comptime E: type, comptime fields: []const []const u8) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (fields) |f| out = out ++ &[_][]const u8{columnName(E, f)};
    return out;
}

/// 定义时就报出写错的关系：列、导航名、直达关系的终点和种类、oneOfMany 取自的导航
fn checkRelation(comptime E: type, comptime n: []const u8, comptime r: Relation) void {
    const what = @typeName(E) ++ "." ++ n;
    for (r.from) |f| if (!@hasField(E, f)) @compileError(@typeName(E) ++ " has no column '" ++ f ++ "'");
    if (r.Through != void and r.from.len > 0 and r.from.len != r.through_from.len) @compileError(what ++ ": from and through_from must match in number");
    if (r.Through != void and r.from.len == 0 and primaryKey(E).len != r.through_from.len) @compileError(what ++ ": the many-to-many relation needs from / to or a primary key");
    if (r.path.len > 0) {
        var cur = E;
        for (r.path) |leg| {
            const lr = relationOf(cur, leg) orelse @compileError(@typeName(cur) ++ " has no navigation '" ++ leg ++ "'");
            if (r.kind == .one and lr.kind != .one) @compileError(what ++ ": '" ++ leg ++ "' is a to-many navigation; use orm.pathMany");
            if (lr.path.len > 0 or lr.pick != null) @compileError(what ++ ": '" ++ leg ++ "' is itself a path / oneOfMany relation; list the plain navigations");
            cur = lr.Target;
        }
        if (cur != r.Target) @compileError(what ++ ": the path ends at " ++ @typeName(cur) ++ ", not " ++ @typeName(r.Target));
    }
    // 带品牌的键（非穷尽的枚举 `enum(i64) { _ }`）：关系两端的类型要一样（OrderId 不能指向 CustomerId，没品牌的列也不行）
    if (r.Through == void and r.on == null and r.path.len == 0 and r.pick == null) {
        const to = if (r.to.len > 0) r.to else primaryKey(r.Target);
        if (to.len == r.from.len) for (r.from, to) |f, t| {
            const A = Unwrap(@FieldType(E, f));
            const B = Unwrap(@FieldType(r.Target, t));
            if (A != B and (isBrand(A) or isBrand(B))) @compileError(what ++ ": " ++ @typeName(E) ++ "." ++ f ++ " is " ++ @typeName(A) ++ " but " ++ @typeName(r.Target) ++ "." ++ t ++ " is " ++ @typeName(B) ++ " (branded keys must match)");
        };
    }
    if (r.pick) |pk| {
        const base = relationOf(E, pk.base) orelse @compileError(@typeName(E) ++ " has no navigation '" ++ pk.base ++ "'");
        if (base.kind != .many or base.Through != void or base.on != null or base.path.len > 0) @compileError(what ++ ": oneOfMany needs a plain one-to-many navigation ('" ++ pk.base ++ "')");
        if (base.Target != r.Target) @compileError(what ++ ": '" ++ pk.base ++ "' leads to " ++ @typeName(base.Target) ++ ", not " ++ @typeName(r.Target));
    }
}

/// 带品牌的整数：非穷尽的枚举（`const UserId = enum(i64) { _ };`）
pub fn isBrand(comptime T: type) bool {
    return @typeInfo(T) == .@"enum" and @typeInfo(T).@"enum".mode == .nonexhaustive;
}

fn relMetaOf(comptime E: type, comptime n: []const u8, comptime r: Relation) Rel {
    var o: Rel = .{ .name = n, .kind = r.kind, .target = tableOf(r.Target), .owner = tableOf(E), .on = r.on, .legs = r.path, .where = r.where, .required = r.required, .filters = r.filters };
    if (r.pick) |pk| {
        const base = relationOf(E, pk.base).?;
        o.from = columnNames(E, base.from);
        o.to = columnNames(r.Target, base.to);
        o.pick = .{ .order = pk.order, .where = pk.where };
    } else {
        o.from = columnNames(E, if (r.Through != void and r.from.len == 0) primaryKey(E) else r.from);
        o.to = columnNames(r.Target, r.to);
    }
    if (r.Through != void) {
        o.through = tableOf(r.Through);
        o.through_from = columnNames(r.Through, r.through_from);
        o.through_to = columnNames(r.Through, r.through_to);
    }
    return o;
}

/// 实体的数据权限 `pub const data_scope = .{ refs.note_self.created_by.eq(chain.ctxValue(.user_id)) };` 在编译期降成 IR。
/// `refs.xxx_self` 是「这张表本身」的引用（作用域 self_scope，refgen 生成）；条件里的常量变成 SQL 字面量，运行期的值用 `chain.ctxValue`。
/// 按语句种类给不同的条件时写成 `.{ .select = .{…}, .update = .{…}, .delete = .{…} }`，没写的种类用 select 的条件；
/// 某种给空的 `.{}` 是这种语句不加条件（如只给改、删加：`.select = .{}`）
fn dataScopeOf(comptime E: type) Table.DataScope {
    comptime {
        const v = E.data_scope;
        const what = @typeName(E) ++ ".data_scope";
        const info = @typeInfo(@TypeOf(v)).@"struct";
        if (info.is_tuple) {
            const e = ruleExpr(what, v, false) orelse @compileError(what ++ " returns no condition");
            return .{ .select = e, .update = e, .delete = e };
        }
        for (info.field_names) |f| if (std.meta.stringToEnum(StatementKind, f) == null and !std.mem.eql(u8, f, "opt_in")) @compileError(what ++ ": '" ++ f ++ "' is not select / update / delete / opt_in");
        if (!@hasField(@TypeOf(v), "select")) @compileError(@typeName(E) ++ ".data_scope: a per-kind data_scope needs .select (the default for the other kinds)");
        const select = ruleExpr(what, v.select, false);
        return .{
            .select = select,
            .update = if (@hasField(@TypeOf(v), "update")) ruleExpr(what, v.update, false) else select,
            .delete = if (@hasField(@TypeOf(v), "delete")) ruleExpr(what, v.delete, false) else select,
            .opt_in = @hasField(@TypeOf(v), "opt_in") and v.opt_in,
        };
    }
}

/// 实体上的规则（data_scope、关系的条件）降成 IR：列只能是这张表自己的（self_scope），owner_ok 时还可以是声明关系的表（owner_scope）
fn ruleExpr(comptime what: []const u8, comptime conds: anytype, comptime owner_ok: bool) ?Expr {
    var lw: Lower = .{};
    var items: []const Expr = &.{};
    for (@typeInfo(@TypeOf(conds)).@"struct".field_names) |i| {
        const C = @FieldType(@TypeOf(conds), i);
        if (@typeInfo(C) != .@"struct" or !@hasDecl(C, "lower")) @compileError(what ++ ": item " ++ i ++ " is not a condition");
        items = items ++ &[_]Expr{C.lower(&.{i}, &lw)};
    }
    if (items.len == 0) return null;
    // 规则是元数据，渲染时没有值可取：条件里的常量（true、"public"）在编译期变成 SQL 字面量
    var lits: [lw.srcs.len]Expr = undefined;
    for (lw.srcs, &lits) |s, *l| {
        if (s.presence) @compileError(what ++ ": optional conditions are not allowed");
        const v = valueAtPath(conds, s.path);
        l.* = .{ .lit = sqlLiteral(what, if (s.pattern != .none and v == .text) .{ .text = comptimePattern(v.text, s.pattern) } else v) };
    }
    const fixed = lits;
    return substitute(what, owner_ok, allOf(items), &fixed);
}

fn valueAtPath(comptime v: anytype, comptime path: []const []const u8) Value {
    if (path.len == 0) return toValue(v);
    if (std.mem.eql(u8, path[0], "?")) return if (v) |x| valueAtPath(x, path[1..]) else .null;
    return valueAtPath(@field(v, path[0]), path[1..]);
}

fn sqlLiteral(comptime what: []const u8, comptime v: Value) []const u8 {
    return switch (v) {
        .null => "NULL",
        .int => |x| std.fmt.comptimePrint("{d}", .{x}),
        .float => |x| std.fmt.comptimePrint("{d}", .{x}),
        .boolean => |x| if (x) "TRUE" else "FALSE",
        .text => |s| blk: {
            // MySQL 默认把反斜杠当转义，两个库写法不一致：不收
            if (std.mem.findScalar(u8, s, '\\') != null) @compileError(what ++ ": string constants with a backslash are not supported");
            var out: []const u8 = "'";
            for (s) |ch| out = out ++ (if (ch == '\'') "''" else &[_]u8{ch});
            break :blk out ++ "'";
        },
        .list => @compileError(what ++ ": lists are not supported"),
    };
}

/// 参数换成字面量，同时检查只用了这张表自己的列（导航、子查询先不支持：隐式 join 进来的表没有自己的作用域）
fn substitute(comptime what: []const u8, comptime owner_ok: bool, comptime e: Expr, comptime lits: []const Expr) Expr {
    const S = struct {
        fn one(comptime x: *const Expr) *const Expr {
            return box(Expr, substitute(what, owner_ok, x.*, lits));
        }
        fn many(comptime xs: []const Expr) []const Expr {
            var out: []const Expr = &.{};
            for (xs) |x| out = out ++ &[_]Expr{substitute(what, owner_ok, x, lits)};
            return out;
        }
    };
    return switch (e) {
        .col => |r| if ((std.mem.eql(u8, r.scope, self_scope) or owner_ok and std.mem.eql(u8, r.scope, owner_scope)) and r.path.len == 0) e else @compileError(what ++ " can only use the table's own columns (navigations are not supported yet)"),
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
        .sql => |x| if (x.kind == .plain) .{ .sql = .{ .parts = x.parts, .args = S.many(x.args) } } else @compileError(what ++ ": aggregates and window functions are not supported"),
        else => @compileError(what ++ ": subqueries, aggregates and window functions are not supported"),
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

/// 乐观锁的版本列：`.version`（非空整数列，初值 0、每次加一），或自定义规则
/// `.{ .field = .rev, .initial = firstRev, .next = nextRev }`（两个函数给初值和下一个版本，如 UUID）
fn versionMeta(comptime E: type) Field {
    const v = E.optimistic_lock;
    if (@TypeOf(v) == @EnumLiteral()) {
        const f = fieldMeta(E, v, "optimistic_lock");
        if (@typeInfo(@FieldType(E, f.name)) != .int) @compileError(@typeName(E) ++ ".optimistic_lock: '" ++ f.name ++ "' must be a non-null integer column");
        return f;
    }
    if (!@hasField(@TypeOf(v), "field") or !@hasField(@TypeOf(v), "initial") or !@hasField(@TypeOf(v), "next")) @compileError(@typeName(E) ++ ".optimistic_lock: a custom version needs .{ .field, .initial, .next }");
    return fieldMeta(E, v.field, "optimistic_lock");
}

fn versionRule(comptime E: type) ?Table.VersionRule {
    if (@TypeOf(E.optimistic_lock) == @EnumLiteral()) return null;
    return .{ .initial = .{ .ext = "@optimistic_lock.initial" }, .next = .{ .ext = "@optimistic_lock.next" } };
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
            const fill: Fill = if (@typeInfo(V) == .@"fn") .{ .ext = "@" ++ decl ++ "." ++ f } else if (V == Fill) @field(rules, f) else @compileError(@typeName(E) ++ "." ++ decl ++ "." ++ f ++ ": the value must be orm.now, orm.ctx(.field), orm.raw(\"…\") or a function");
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
        // 非穷尽的枚举（`enum(i64) { _ }`）是带品牌的整数（主键、外键的新类型）：存整数
        .@"enum" => |e| if (e.mode == .nonexhaustive) .{ .int = @intCast(@intFromEnum(v)) } else .{ .text = @tagName(v) },
        .enum_literal => .{ .text = @tagName(v) },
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
    /// 只在这个导航上关掉的过滤条件（`u.posts().without(.soft_delete)`）
    filters: Filters = .{},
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
    /// 对多上按顺序取第 index 条的一列：(SELECT arg FROM … ORDER BY … LIMIT 1 OFFSET index)
    sub_pick: struct { sub: *const Sub, arg: *const Expr, order: []const Order, index: *const Expr },
    /// 分组 join 的聚合（groupJoin）：同一个导航（同样的 where）上的几个聚合共用一个
    /// `LEFT JOIN (SELECT 关联列, 聚合… FROM 子表 WHERE … GROUP BY 关联列)`；count 没有子项时是 0
    group_agg: struct { sub: *const Sub, op: AggOp, arg: ?*const Expr, filter: []const Expr = &.{} },
    /// `e IN (子查询)`：子查询只选一列，不关联外层（列引用的作用域是它自己的）
    in_sub: struct { e: *const Expr, q: *const SelectSpec, negated: bool = false },
    /// 标量子查询：只选一列、至多一行
    scalar_sub: *const SelectSpec,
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

/// 实体声明里「这张表本身」的作用域名（data_scope 的条件、关系的目标表）：规划器写出条件时换成表在语句里的别名
pub const self_scope = "~self";

/// 关系的条件里「声明关系的表」的作用域名（manyOn / oneOn）
pub const owner_scope = "~owner";

/// upsert 的 onlyIf 里「这次要插入的值」（PG 的 EXCLUDED）
pub const excluded_scope = "~excluded";

/// jsonSome 里 JSON 数组的一个元素（`chain.elemText(.sku)`）
pub const elem_scope = "~elem";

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
/// text：list 的元素都写成文字（NULL 仍是 NULL），批量写入的 `CAST($n AS text[])` 用，库里再转成列的类型
/// json：值写成 JSON 文字（jsonSet 的值、jsonMerge 的对象，语句里是 `CAST($n AS jsonb)`）。
/// encode：列类型自己把要找的文字变成参数（可分段的加密列上的 LIKE：密文上找密文）
pub const Src = struct {
    path: []const []const u8,
    presence: bool = false,
    pattern: Pattern = .none,
    list: bool = false,
    elem: []const u8 = "",
    text: bool = false,
    json: bool = false,
    encode: ?*const fn (std.mem.Allocator, Value, Pattern) anyerror!Value = null,
};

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

    /// 值写成 JSON 文字的参数（见 Src.json）
    pub fn jsonParam(comptime self: *Lower, comptime path: []const []const u8) Expr {
        return .{ .param = self.add(.{ .path = path, .json = true }) };
    }

    /// LIKE 的模式参数，由列类型自己编码（见 Src.encode）
    pub fn encodedPattern(comptime self: *Lower, comptime path: []const []const u8, comptime p: Pattern, comptime f: *const fn (std.mem.Allocator, Value, Pattern) anyerror!Value) Expr {
        return .{ .param = self.add(.{ .path = path, .pattern = p, .encode = f }) };
    }

    /// 同 listOf，元素写成文字（见 Src.text）
    pub fn textList(comptime self: *Lower, comptime path: []const []const u8, comptime elem: []const u8) Expr {
        return .{ .param = self.add(.{ .path = path, .list = true, .elem = elem, .text = true }) };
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

/// right：之前的表都可能是 NULL，它们的过滤条件移进这个 ON；cross：没有 ON，过滤条件在 WHERE
pub const JoinKind = enum { inner, left, right, cross };

/// 显式 join：一张表以自己的作用域名（别名）进来，它的列和导航和根表一样用。
/// filters：只在这张表上关掉的过滤条件
/// source：join 的是子查询（派生表 `s.of(q)`），table 是它的派生实体
pub const JoinSpec = struct { kind: JoinKind, table: *const Table, scope: []const u8, on: []const Expr, filters: Filters = .{}, source: ?*const SelectSpec = null };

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
    /// data_scope 按哪种语句取条件（写入前读「改之前的行」时和那条写入一致）
    scope_kind: StatementKind = .select,
    /// 根表是子查询：`FROM (source) t0`（asTable、union_ 的结果），table 是派生实体；根表的过滤条件在子查询里加过了
    source: ?*const SelectSpec = null,
    /// 接在这条之后的 UNION / UNION ALL（只当子查询用：成员不带 ORDER BY / LIMIT）
    unions: []const SetOp = &.{},
    /// 前面的 WITH：按顺序写，后面的可以读前面的；有递归的（step 不是 null）时写 WITH RECURSIVE
    ctes: []const Cte = &.{},

    pub const SetOp = struct { all: bool, q: *const SelectSpec };
    /// `名字 (列, …) AS (q [UNION ALL step])`：step 是递归的一步（读这个 CTE 自己）
    pub const Cte = struct { name: []const u8, columns: []const []const u8, q: *const SelectSpec, step: ?*const SelectSpec = null };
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
    /// update / delete 的 orderBy + limit：写成 `WHERE 主键 IN (SELECT 主键 … ORDER BY … LIMIT n)`（分批改 / 删）
    order_by: []const Order = &.{},
    limit: ?Expr = null,
    /// INSERT … SELECT：列是 set 的字段（子查询按同样的顺序选），不加规则填的列
    from_query: ?*const SelectSpec = null,
    /// update 时版本列换成下一个（ignoreVersion 关掉）
    bump_version: bool = true,
    /// 批量：set 的每项是一个文字数组参数（每行一个元素），库里用 UNNEST 展开。
    /// insert：`INSERT … SELECT CAST(u.列 AS 类型) … FROM UNNEST(…) AS u(…)`；
    /// update：`UPDATE … SET 列 = CAST(u.列 AS 类型) FROM UNNEST(…) AS u(…) WHERE 主键 = u.主键`（unnest_keys 是主键、版本的数组参数）
    unnest: bool = false,
    unnest_keys: []const Assign = &.{},

    pub const Assign = struct { field: []const u8, e: Expr };
    /// 冲突的列（字段名，主键或唯一约束）；update 是 null 时什么都不做，否则用这次要插入的值覆盖这几列；
    /// where：只在条件成立时覆盖（根表的列是现有的行，excluded_scope 的列是要插入的）
    pub const Conflict = struct { keys: []const []const u8, update: ?[]const []const u8, where: []const Expr = &.{} };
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
    /// 明确打开的（`use(.x)`）：另一层关掉了也开，默认关着的（opt_in 的 data_scope）也加
    forced: Forced = .{},

    pub const Forced = struct { soft_delete: bool = false, tenant: bool = false, data_scope: bool = false };

    pub fn off(f: Filters, x: Filter) Filters {
        var out = f;
        switch (x) {
            inline else => |t| {
                @field(out, @tagName(t)) = false;
                @field(out.forced, @tagName(t)) = false;
            },
        }
        return out;
    }

    pub fn use(f: Filters, x: Filter) Filters {
        var out = f;
        switch (x) {
            inline else => |t| {
                @field(out, @tagName(t)) = true;
                @field(out.forced, @tagName(t)) = true;
            },
        }
        return out;
    }

    /// 全关：租户是受保护的，要关得单独 `.without(.tenant)`（同 easy-query-ts 的 skip: 'all'）
    pub fn offAll(f: Filters) Filters {
        return f.off(.soft_delete).off(.data_scope);
    }

    /// 两层开关合起来（语句和执行器、关系和语句）：都开着才开，任一层明确打开的开
    pub fn both(a: Filters, b: Filters) Filters {
        var out: Filters = .{};
        inline for (.{ "soft_delete", "tenant", "data_scope" }) |n| {
            @field(out.forced, n) = @field(a.forced, n) or @field(b.forced, n);
            @field(out, n) = @field(a, n) and @field(b, n) or @field(out.forced, n);
        }
        return out;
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
        /// Inner 是指针、或是按值传的包装（orm.readOnly(&db) 这类，不是事务）时方法收值；是事务本身时收指针（要改它的状态）
        const by_value = by_ptr or !(@hasDecl(Base, "transactional") and Base.transactional);
        const Recv = if (by_value) Self else *Self;
        /// without / use 里包的那个：按值传的照样按值，事务取地址
        const Ref = if (by_value) Inner else *Base;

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
        pub fn without(self: Recv, comptime f: Filter) Scoped(Ref, Ctx, on.off(f)) {
            return .{ .inner = if (by_value) self.inner else &self.inner, .ctx = self.ctx };
        }

        /// 打开一个过滤条件：默认关着的（opt_in 的 data_scope）也加，语句上关了也加
        pub fn use(self: Recv, comptime f: Filter) Scoped(Ref, Ctx, on.use(f)) {
            return .{ .inner = if (by_value) self.inner else &self.inner, .ctx = self.ctx };
        }
    };
}

/// 执行器 begin() 得到的事务类型
fn TxOf(comptime Db: type) type {
    const R = @typeInfo(@TypeOf(Db.begin)).@"fn".return_type.?;
    return @typeInfo(R).error_union.payload;
}

// relations.test.ts:69 makes the target nullable when any column of a composite key is nullable
test "复合外键有一列可空时导航可空；required 的不可空" {
    const B = struct {
        x: i64,
        y: i64,
        pub const table = "t_b";
    };
    const A = struct {
        x: i64,
        y: i64,
        z: ?i64,
        pub const table = "t_a";
    };
    try std.testing.expect(comptime relNullable(A, one(B, .{ .x, .z }, .{ .x, .y })));
    try std.testing.expect(comptime !relNullable(A, one(B, .{ .x, .y }, .{ .x, .y })));
    try std.testing.expect(comptime !relNullable(A, one(B, .{ .x, .z }, .{ .x, .y }).with(.{ .required = true })));
    // 任意条件、固定条件的对一关系可能取不到
    try std.testing.expect(comptime relNullable(A, .{ .kind = .one, .Target = B, .on = .{ .lit = "TRUE" } }));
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
    try std.testing.expectEqualStrings("user_id", roles.through_from[0]);
    try std.testing.expectEqualStrings("content", tableOf(schema.Comment).column("body").?);
    try std.testing.expectEqualStrings("deleted_at", tableOf(schema.Article).soft_delete.?.column);
}
