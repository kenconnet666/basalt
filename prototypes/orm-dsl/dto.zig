//! 投影 D：调用方声明结果结构体（DTO），按字段生成 select 列表；字段是一对多关系的切片时，
//! 用第二条查询按父键批量取回、拼成对象树（同 easy-query 的 selectAutoInclude）。
//!
//!     const UserView = struct {
//!         id: i64,
//!         name: []const u8,
//!         company_name: ?[]const u8,          // 路径经过 LEFT JOIN，必须是可空类型，写成 []const u8 是编译错误
//!         posts: []const PostView,            // 一对多：第二条查询
//!         pub const from = User;
//!         pub const paths = .{ .company_name = "company.name" };
//!     };
//!     const users = try dto.fetch(UserView, db, arena, .{ .where = .{ .age = .{ .ge = 18 } } });
//!
//! 结果类型是调用方自己写的结构体，ZLS 看得见、能补全（@Struct 造的类型 ZLS 推不出）。
//! 条件和排序借用字面量前端，路径字符串借用文字前端的解析。

const std = @import("std");
const orm = @import("orm.zig");
const literal = @import("literal.zig");
const text = @import("text.zig");

const Include = struct { field: []const u8, rel: orm.Relation, Child: type, key_as: []const u8 };

const Projection = struct { columns: []const orm.Column, includes: []const Include };

/// 按 DTO 的字段生成列：普通字段按路径取值并检查类型，一对多字段变成 include（并把父键作为隐藏列一起取出来）。
fn project(comptime View: type) Projection {
    const E = View.from;
    const info = @typeInfo(View).@"struct";
    var cols: []const orm.Column = &.{};
    var incs: []const Include = &.{};
    for (info.field_names, info.field_types) |name, T| {
        if (orm.relationOf(E, name)) |rel| if (rel.kind == .many) {
            const p = @typeInfo(T);
            if (p != .pointer or p.pointer.size != .slice) @compileError(@typeName(View) ++ "." ++ name ++ " is a to-many relation; declare it as []const SomeView");
            const key_as = "__k_" ++ name;
            cols = cols ++ &[_]orm.Column{.{ .e = orm.col("", "", rel.from), .as = key_as }};
            incs = incs ++ &[_]Include{.{ .field = name, .rel = rel, .Child = p.pointer.child, .key_as = key_as }};
            continue;
        };
        const path = if (@hasDecl(View, "paths") and @hasField(@TypeOf(View.paths), name)) @field(View.paths, name) else name;
        const t = text.expr(E, path);
        if (t.T != T) @compileError(@typeName(View) ++ "." ++ name ++ " is " ++ @typeName(T) ++ " but `" ++ path ++ "` gives " ++ @typeName(t.T) ++
            (if (orm.Nullable(T) == t.T) " (it goes through a LEFT JOIN and may be NULL)" else ""));
        cols = cols ++ &[_]orm.Column{.{ .e = t.e, .as = name }};
    }
    return .{ .columns = cols, .includes = incs };
}

fn mainSpec(comptime View: type, comptime Args: type) orm.SelectSpec {
    var s = literal.spec(View.from, Args);
    s.columns = project(View).columns;
    return s;
}

/// include 的第二条查询：子表的列 + 关联列（__parent），条件是关联列 = ANY(父键数组)。
fn childSpec(comptime inc: Include) orm.SelectSpec {
    var l: orm.Lower = .{};
    const key = orm.col("", "", inc.rel.to);
    const cond = orm.cmp(.eq_any, key, l.param(&.{"keys"}));
    return .{
        .Entity = inc.Child.from,
        .columns = project(inc.Child).columns ++ &[_]orm.Column{.{ .e = key, .as = "__parent" }},
        .where = &.{cond},
        .order_by = if (@hasDecl(inc.Child, "order_by")) literal.order(inc.Child.from, "", @TypeOf(inc.Child.order_by)) else &.{},
        .srcs = l.srcs,
    };
}

/// 执行器只要求一个方法：`query(sql, params) ![]const []const orm.Value`（真驱动、假驱动都行）。
pub fn fetch(comptime View: type, db: anytype, arena: std.mem.Allocator, args: anytype) ![]View {
    const t = comptime orm.compile(mainSpec(View, @TypeOf(args)));
    return (try load(View, t, db, arena, args)).items;
}

fn Loaded(comptime View: type) type {
    return struct { items: []View, rows: []const []const orm.Value };
}

fn load(comptime View: type, comptime t: orm.Template, db: anytype, arena: std.mem.Allocator, args: anytype) !Loaded(View) {
    var sql: std.Io.Writer.Allocating = .init(arena);
    var params: [64]orm.Value = undefined;
    const n = try orm.render(t, args, &sql.writer, &params);
    const rows = try db.query(sql.written(), params[0..n]);

    const items = try arena.alloc(View, rows.len);
    for (rows, items) |row, *item| item.* = try decode(View, t.columns, row);

    inline for (comptime project(View).includes) |inc| {
        const key_at = comptime indexOf(t.columns, inc.key_as);
        // 父键去重后一次取回全部子项，再按 __parent 分组挂回各自的父项
        var keys: std.ArrayList(orm.Value) = .empty;
        for (rows) |row| if (!containsValue(keys.items, row[key_at])) try keys.append(arena, row[key_at]);
        const ct = comptime orm.compile(childSpec(inc));
        const children = try load(inc.Child, ct, db, arena, .{ .keys = @as([]const orm.Value, keys.items) });
        const parent_at = comptime indexOf(ct.columns, "__parent");
        for (rows, items) |row, *item| {
            var list: std.ArrayList(inc.Child) = .empty;
            for (children.rows, children.items) |cr, child| if (std.meta.eql(cr[parent_at], row[key_at])) try list.append(arena, child);
            @field(item, inc.field) = list.items;
        }
    }
    return .{ .items = items, .rows = rows };
}

fn containsValue(list: []const orm.Value, v: orm.Value) bool {
    for (list) |x| if (std.meta.eql(x, v)) return true;
    return false;
}

fn indexOf(comptime names: []const []const u8, comptime name: []const u8) usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    @compileError("no result column '" ++ name ++ "'");
}

/// 一行 → DTO；一对多字段先空着，由 include 填。
fn decode(comptime View: type, comptime columns: []const []const u8, row: []const orm.Value) !View {
    var out: View = undefined;
    const info = @typeInfo(View).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (comptime isInclude(View, name)) {
            @field(out, name) = &.{};
        } else {
            @field(out, name) = try fromValue(T, row[comptime indexOf(columns, name)]);
        }
    }
    return out;
}

fn isInclude(comptime View: type, comptime name: []const u8) bool {
    for (project(View).includes) |inc| if (std.mem.eql(u8, inc.field, name)) return true;
    return false;
}

fn fromValue(comptime T: type, v: orm.Value) !T {
    if (@typeInfo(T) == .optional) return if (v == .null) null else try fromValue(@typeInfo(T).optional.child, v);
    return switch (@typeInfo(T)) {
        .int => if (v == .int) @intCast(v.int) else error.TypeMismatch,
        .float => if (v == .float) @floatCast(v.float) else error.TypeMismatch,
        .bool => if (v == .boolean) v.boolean else error.TypeMismatch,
        else => if (T == []const u8 and v == .text) v.text else error.TypeMismatch,
    };
}

const schema = @import("schema.zig");

/// 按顺序给出预先定好的结果，记下执行过的 SQL。
const FakeDb = struct {
    responses: []const []const []const orm.Value,
    sqls: [8][]const u8 = undefined,
    count: usize = 0,
    arena: std.mem.Allocator,

    pub fn query(db: *FakeDb, sql: []const u8, params: []const orm.Value) ![]const []const orm.Value {
        _ = params;
        db.sqls[db.count] = try db.arena.dupe(u8, sql);
        db.count += 1;
        return db.responses[db.count - 1];
    }
};

const CommentView = struct {
    body: []const u8,
    pub const from = schema.Comment;
};

const PostView = struct {
    title: []const u8,
    author: []const u8,
    comments: []const CommentView,
    pub const from = schema.Post;
    pub const paths = .{ .author = "user.name" };
    pub const order_by = .{ .score = .desc };
};

const UserView = struct {
    id: i64,
    name: []const u8,
    company_name: ?[]const u8,
    post_count: i64,
    posts: []const PostView,
    pub const from = schema.User;
    pub const paths = .{ .company_name = "company.name", .post_count = "posts.count()" };
};

test "DTO：按字段生成列、两层 include 拼成对象树" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var db: FakeDb = .{ .arena = arena, .responses = &.{
        // 用户：id, name, company_name, post_count, __k_posts
        &.{
            &.{ .{ .int = 1 }, .{ .text = "ann" }, .{ .text = "Acme" }, .{ .int = 2 }, .{ .int = 1 } },
            &.{ .{ .int = 2 }, .{ .text = "bob" }, .null, .{ .int = 0 }, .{ .int = 2 } },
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

    const users = try fetch(UserView, &db, arena, .{ .where = .{ .age = .{ .ge = 18 } }, .order_by = .{ .id = .asc } });

    try std.testing.expectEqualStrings("SELECT t0.id AS id, t0.name AS name, t1.name AS company_name," ++
        " (SELECT COUNT(*) FROM t_post t2 WHERE t2.user_id = t0.id) AS post_count, t0.id AS __k_posts" ++
        " FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id WHERE t0.age >= $1 ORDER BY t0.id", db.sqls[0]);
    try std.testing.expectEqualStrings("SELECT t0.title AS title, t1.name AS author, t0.id AS __k_comments, t0.user_id AS __parent" ++
        " FROM t_post t0 LEFT JOIN t_user t1 ON t1.id = t0.user_id WHERE t0.user_id = ANY($1) ORDER BY t0.score DESC", db.sqls[1]);
    try std.testing.expectEqualStrings("SELECT t0.content AS body, t0.post_id AS __parent FROM t_comment t0 WHERE t0.post_id = ANY($1)", db.sqls[2]);

    try std.testing.expectEqual(2, users.len);
    try std.testing.expectEqualStrings("Acme", users[0].company_name.?);
    try std.testing.expectEqual(null, users[1].company_name);
    try std.testing.expectEqual(2, users[0].posts.len);
    try std.testing.expectEqual(0, users[1].posts.len);
    try std.testing.expectEqualStrings("comptime", users[0].posts[1].title);
    try std.testing.expectEqual(2, users[0].posts[0].comments.len);
    try std.testing.expectEqual(0, users[0].posts[1].comments.len);
    try std.testing.expectEqualStrings("+1", users[0].posts[0].comments[1].body);
}
