//! 移植自 easy-query-ts `packages/test/test/tree.test.ts`（提交 817d60b）：自关联的树。
//! toTree 在 P2。和原版的不同：descendantsOf / ancestorsOf 默认不含起点自己（原版默认含），含的话写 `.self = true`；
//! 上级列写在实体上（`pub const tree = .{ .parent = .parent_id }`），不在调用处传。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Dept = fixture.Dept;
const d = refs.dept;
const Name = struct { name: []const u8 };

///        1 总部
///       ├─ 2 研发 ── 4 前端
///       └─ 3 销售
///        5 子公司（另一棵树）
fn depts() !fixture.Env {
    var env = try fixture.open();
    errdefer env.deinit();
    const rows = [_]Dept{
        .{ .id = 1, .parent_id = null, .name = "总部" },
        .{ .id = 2, .parent_id = 1, .name = "研发" },
        .{ .id = 3, .parent_id = 1, .name = "销售" },
        .{ .id = 4, .parent_id = 2, .name = "前端" },
        .{ .id = 5, .parent_id = null, .name = "子公司" },
    };
    _ = try chain.insert(Dept).values(@as([]const Dept, &rows)).execute(env.db, env.arena());
    return env;
}

fn expectNames(expected: []const []const u8, rows: []const Name) !void {
    try expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try expectEqualStrings(e, r.name);
}

// tree.test.ts:80 descendantsOf：某个节点的全部下级（默认含它自己），之后照常 where、select、toTree
test "descendantsOf：某个节点的全部下级（.self = true 时含它自己），之后照常 orderBy、select" {
    var env = try depts();
    defer env.deinit();
    try expectNames(&.{ "总部", "研发", "销售", "前端" }, try chain.descendantsOf(Dept, 1, .{ .self = true }).orderBy(.{d.id}).select(Name, .{}).toList(env.db, env.arena()));
    try expectNames(&.{"前端"}, try chain.descendantsOf(Dept, 2, .{}).select(Name, .{}).toList(env.db, env.arena()));
}

// tree.test.ts:94 ancestorsOf：某个节点的全部上级（默认含它自己）
test "ancestorsOf：某个节点的全部上级" {
    var env = try depts();
    defer env.deinit();
    try expectNames(&.{ "总部", "研发" }, try chain.ancestorsOf(Dept, 4, .{}).orderBy(.{d.id}).select(Name, .{}).toList(env.db, env.arena()));
    try expectNames(&.{ "总部", "研发", "前端" }, try chain.ancestorsOf(Dept, 4, .{ .self = true }).orderBy(.{d.id}).select(Name, .{}).toList(env.db, env.arena()));
}
