//! 代码生成的表引用（实验）：读实体模块，给每个实体写一个泛型结构体——列是字段，导航是方法。
//! 方法的返回类型只在用到时才分析：用到哪条路径才展开哪条，层数不限；生成的是普通源码，ZLS 能补全。
//! 对应 easy-query Java 版用 APT 生成代理类（`u.company().name()`）。
//!
//! 用法（在本目录）：zig run --dep schema -Mroot=refgen.zig -Mschema=schema.zig -- refs.zig schema.zig
//! 第一个参数是输出文件，第二个是生成的文件里怎么 @import 实体模块。正式版放进构建脚本，实体变了自动重生成。

const std = @import("std");
const schema = @import("schema");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    var out: std.Io.Writer.Allocating = .init(init.gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print(
        \\// 生成的，不要手改：zig run --dep schema -Mroot=refgen.zig -Mschema={s} -- {s} {s}
        \\const chain = @import("chain.zig");
        \\const orm = @import("orm.zig");
        \\const schema = @import("{s}");
        \\
    , .{ args[2], args[1], args[2], args[2] });
    inline for (@typeInfo(schema).@"struct".decl_names) |name| {
        const E = @field(schema, name);
        if (@TypeOf(E) == type and @typeInfo(E) == .@"struct" and @hasDecl(E, "table")) try entity(w, name, E);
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

fn category(comptime T: type) []const u8 {
    const U = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    return switch (@typeInfo(U)) {
        .int, .float => "NumCol",
        .pointer => |p| if (p.size == .slice and p.child == u8) "TextCol" else "Col",
        else => "Col",
    };
}

fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    return full[(std.mem.findScalarLast(u8, full, '.') orelse return full) + 1 ..];
}

fn entity(w: *std.Io.Writer, comptime name: []const u8, comptime E: type) !void {
    try w.print("\n/// 根上的 {s} 引用\npub const {s}: {s}(\"\", \"\", false) = .{{}};\n", .{ name, comptime snake(name), name });
    try w.print("\n/// {s}（{s}）\npub fn {s}(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {{\n    return struct {{\n", .{ name, E.table, name });
    try w.print("        pub const Entity = schema.{s};\n", .{name});
    try w.print("        /// 带别名的引用，显式 join 用：`.innerJoin(refs.{s}.as(\"x\"), .{{…}})`\n", .{comptime snake(name)});
    try w.print("        pub fn as(_: @This(), comptime alias: []const u8) {s}(alias, \"\", false) {{\n            return .{{}};\n        }}\n", .{name});
    inline for (@typeInfo(E).@"struct".field_names, @typeInfo(E).@"struct".field_types) |f, T| {
        // 内置类型（i64、?i32、[]const u8）直接写名字：ZLS 显示得出；自定义类型用 @FieldType 取
        const tn = @typeName(T);
        const type_text = if (comptime std.mem.findScalar(u8, tn, '.') == null) tn else "@FieldType(schema." ++ name ++ ", \"" ++ f ++ "\")";
        // 列的类别在这里选好（文本 / 数字 / 其他），补全里只出现这类的方法
        try w.print("        {s}: chain.{s}(scope, path, \"{s}\", {s}, nullable) = .{{}},\n", .{ f, comptime category(T), f, type_text });
    }
    if (@hasDecl(E, "relations")) {
        inline for (@typeInfo(@TypeOf(E.relations)).@"struct".field_names) |rn| {
            const rel = @field(E.relations, rn);
            const target = shortName(rel.Target);
            switch (rel.kind) {
                .one => {
                    const fk_optional = @typeInfo(@FieldType(E, rel.from)) == .optional;
                    try w.print("        /// 多对一 → {s}\n        pub fn {s}(_: @This()) {s}(scope, orm.joinPath(path, \"{s}\"), {s}) {{\n            return .{{}};\n        }}\n", .{ target, rn, target, rn, if (fk_optional) "true" else "nullable" });
                },
                .many => {
                    try w.print("        /// 一对多 → {s}\n        pub fn {s}(_: @This()) chain.ManyOf(schema.{s}, schema.{s}, scope, path, \"{s}\", {s}(chain.innerScope(scope, path, \"{s}\"), \"\", false)) {{\n            return .empty;\n        }}\n", .{ target, rn, name, target, rn, target, rn });
                },
            }
        }
    }
    try w.writeAll("    };\n}\n");
}
