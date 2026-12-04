//! 代码生成的表引用：读实体模块，给每个实体写一个泛型结构体——列是字段，导航是方法。
//! 方法的返回类型只在用到时才分析：用到哪条路径才展开哪条，层数不限；生成的是普通源码，ZLS 能补全。
//! 对应 easy-query Java 版用 APT 生成代理类（`u.company().name()`）。
//!
//! 用户定：生成的文件进仓库。`zig build gen-refs` 重生成，`zig build test` 里用 --check 核对它和实体对得上。
//! 参数：输出文件、哪组实体（src/tests.zig 里的声明名：schema 是 ORM 自己的测试实体，port 是移植的 easy-query-ts 测试的 fixture）、
//! 生成的文件里怎么 @import 实体模块、怎么 @import orm 目录（相对路径的前缀），可选 --check（只比较不写）。

const std = @import("std");
// 实体模块经测试的根模块拿：模块根是 src，实体用到的 chain、jsonc 等都 import 得到
const roots = @import("tests");
const orm = roots.orm;
const groups = .{ "schema", "port" };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 5) return error.Usage;
    const check = args.len > 5 and std.mem.eql(u8, args[5], "--check");
    var out: std.Io.Writer.Allocating = .init(init.gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print(
        \\// 生成的，不要手改：实体变了跑 zig build gen-refs
        \\const chain = @import("{s}chain.zig");
        \\const orm = @import("{s}orm.zig");
        \\const schema = @import("{s}");
        \\
    , .{ args[4], args[4], args[3] });
    inline for (groups) |g| if (std.mem.eql(u8, args[2], g)) {
        const schema = @field(roots, g);
        inline for (@typeInfo(schema).@"struct".decl_names) |name| {
            const E = @field(schema, name);
            if (@TypeOf(E) == type and @typeInfo(E) == .@"struct" and (@hasDecl(E, "table") or comptime orm.isDerived(E))) try entity(w, name, E);
        }
    };
    if (check) {
        const old = std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.gpa, .limited(16 << 20)) catch "";
        defer if (old.len > 0) init.gpa.free(old);
        if (!std.mem.eql(u8, old, out.written())) {
            std.debug.print("{s} is out of date with the entities; run `zig build gen-refs`\n", .{args[1]});
            std.process.exit(1);
        }
        return;
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = out.written() });
}

/// UserRole → user_role（值用 snake_case）
fn snake(comptime name: []const u8) []const u8 {
    var out: []const u8 = "";
    for (name, 0..) |ch, i| {
        if (std.ascii.isUpper(ch) and i > 0) out = out ++ "_";
        out = out ++ &[_]u8{std.ascii.toLower(ch)};
    }
    return out;
}

fn joinAll(comptime legs: []const []const u8) []const u8 {
    var out: []const u8 = "";
    for (legs, 0..) |l, i| out = out ++ (if (i > 0) "." else "") ++ l;
    return out;
}

fn category(comptime T: type) []const u8 {
    const U = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    return switch (@typeInfo(U)) {
        .int, .float => "NumCol",
        // 自己声明 numeric 的列类型（orm.Decimal）是数字列；temporal 是时间列；array_column 是数组列；
        // searchable 的（可分段的加密列）是文本列；没有 toSql 的结构体是 JSON 列
        .@"struct" => if (@hasDecl(U, "numeric") and U.numeric) "NumCol" else if (@hasDecl(U, "temporal") and U.temporal) "TimeCol" else if (@hasDecl(U, "array_column")) "ArrCol" else if (@hasDecl(U, "searchable") and U.searchable) "TextCol" else if (orm.types.isJson(U)) "JsonCol" else "Col",
        .pointer => |p| if (p.size == .slice and p.child == u8) "TextCol" else if (orm.types.isJson(U)) "JsonCol" else "Col",
        else => "Col",
    };
}

fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    return full[(std.mem.findScalarLast(u8, full, '.') orelse return full) + 1 ..];
}

/// 派生实体（子查询 / CTE 的行）：只有列，加上显式 join 用的 as 和接子查询的 of
fn derived(w: *std.Io.Writer, comptime name: []const u8, comptime E: type) !void {
    try w.print("\n/// 根上的 {s} 引用\npub const {s}: {s}(\"\", \"\", false) = .{{}};\n", .{ name, comptime snake(name), name });
    try w.print("\n/// {s}（派生实体，当 CTE 时叫 {s}）\npub fn {s}(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {{\n    return struct {{\n", .{ name, E.derived, name });
    try w.print("        pub const Entity = schema.{s};\n", .{name});
    try w.print("        /// 带别名的引用，显式 join 用：`.innerJoin(refs.{s}.as(\"x\"), .{{…}})`（读 with(...) 的 CTE）\n", .{comptime snake(name)});
    try w.print("        pub fn as(_: @This(), comptime alias: []const u8) {s}(alias, \"\", false) {{\n            return .{{}};\n        }}\n", .{name});
    try w.writeAll("        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`\n");
    try w.writeAll("        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {\n            return .{ .q = q };\n        }\n");
    try columns(w, name, E, "", "        ");
    try w.writeAll("    };\n}\n");
}

/// 列是字段；值对象是一个嵌套的结构体（`s.address.geo.lat`），里面的列名是 `address__geo__lat`
fn columns(w: *std.Io.Writer, comptime name: []const u8, comptime T: type, comptime pre: []const u8, comptime indent: []const u8) !void {
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |f, FT| {
        if (comptime orm.isEmbedded(T, f)) {
            try w.print("{s}/// 值对象\n{s}{s}: struct {{\n", .{ indent, indent, f });
            try columns(w, name, FT, pre ++ f ++ "__", indent ++ "    ");
            try w.print("{s}}} = .{{}},\n", .{indent});
        } else {
            // 内置类型（i64、?i32、[]const u8）直接写名字：ZLS 显示得出；自定义类型用 @FieldType / orm.ColumnType 取
            const tn = @typeName(FT);
            const type_text = if (comptime std.mem.findScalar(u8, tn, '.') == null) tn else if (pre.len == 0) "@FieldType(schema." ++ name ++ ", \"" ++ f ++ "\")" else "orm.ColumnType(schema." ++ name ++ ", \"" ++ pre ++ f ++ "\")";
            // 列的类别在这里选好（文本 / 数字 / 其他），补全里只出现这类的方法
            try w.print("{s}{s}: chain.{s}(scope, path, \"{s}\", {s}, nullable) = .{{}},\n", .{ indent, f, comptime category(FT), pre ++ f, type_text });
        }
    }
}

fn entity(w: *std.Io.Writer, comptime name: []const u8, comptime E: type) !void {
    if (comptime orm.isDerived(E)) return derived(w, name, E);
    try w.print("\n/// 根上的 {s} 引用\npub const {s}: {s}(\"\", \"\", false) = .{{}};\n", .{ name, comptime snake(name), name });
    // 实体上的规则用的引用（规划器按表出现的地方写出别名）：「这张表本身」（data_scope、关系的目标表）、
    // 「声明关系的表」（manyOn / oneOn 的条件）
    try w.print("/// {s} 自己这张表：data_scope、关系的条件里指目标表\npub const {s}_self: {s}(chain.self_scope, \"\", false) = .{{}};\n", .{ name, comptime snake(name), name });
    try w.print("/// 声明关系的 {s}：manyOn / oneOn 的条件里用\npub const {s}_owner: {s}(chain.owner_scope, \"\", false) = .{{}};\n", .{ name, comptime snake(name), name });
    try w.print("\n/// {s}（{s}）\npub fn {s}(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {{\n    return struct {{\n", .{ name, E.table, name });
    try w.print("        pub const Entity = schema.{s};\n", .{name});
    try w.print("        /// 带别名的引用，显式 join 用：`.innerJoin(refs.{s}.as(\"x\"), .{{…}})`\n", .{comptime snake(name)});
    try w.print("        pub fn as(_: @This(), comptime alias: []const u8) {s}(alias, \"\", false) {{\n            return .{{}};\n        }}\n", .{name});
    try columns(w, name, E, "", "        ");
    // 计算属性：同名的方法，返回实体上那个函数给的表达式
    if (@hasDecl(E, "computed")) {
        _ = orm.tableOf(E); // 名字和列、导航重名时在这里报错
        inline for (@typeInfo(E.computed).@"struct".decl_names) |cn| {
            try w.print("        /// 计算属性\n        pub fn {s}(self: @This()) @TypeOf(schema.{s}.computed.{s}(self)) {{\n            return schema.{s}.computed.{s}(self);\n        }}\n", .{ cn, name, cn, name, cn });
        }
    }
    if (@hasDecl(E, "relations")) {
        inline for (@typeInfo(@TypeOf(E.relations)).@"struct".field_names) |rn| {
            const rel = @field(E.relations, rn);
            const target = shortName(rel.Target);
            switch (rel.kind) {
                .one => {
                    // pathOne 写成一段段的多对一路径：和手写的 p.user().company() 共用 JOIN
                    const hop = if (rel.path.len > 0) comptime joinAll(rel.path) else rn;
                    const kind = if (rel.path.len > 0) "直达的多对一" else if (rel.pick != null) "对多里取一条" else if (rel.on != null) "任意条件的多对一" else "多对一";
                    try w.print("        /// {s} → {s}\n        pub fn {s}(_: @This()) {s}(scope, orm.joinPath(path, \"{s}\"), {s}) {{\n            return .{{}};\n        }}\n", .{ kind, target, rn, target, hop, if (comptime orm.relNullable(E, rel)) "true" else "nullable" });
                },
                .many => {
                    const kind = if (rel.path.len > 0) "直达的对多" else if (rel.on != null) "任意条件的一对多" else if (rel.Through != void) "多对多" else "一对多";
                    try w.print("        /// {s} → {s}\n        pub fn {s}(_: @This()) chain.ManyOf(schema.{s}, schema.{s}, scope, path, \"{s}\", {s}(chain.innerScope(scope, path, \"{s}\"), \"\", false)) {{\n            return .empty;\n        }}\n", .{ kind, target, rn, name, target, rn, target, rn });
                },
            }
        }
    }
    try w.writeAll("    };\n}\n");
}
