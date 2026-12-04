//! 移植自 easy-query-ts `packages/test/test/tree.test.ts`（提交 817d60b）：自关联的树。
//! 和原版的不同：toTree 的结果类型里要声明 `children: []const @This() = &.{}`；有环时只返回 error.TreeCycle（不列编号）；descendantsOf / ancestorsOf 默认不含起点自己（原版默认含），含的话写 `.self = true`；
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

/// toTree 的节点：children 有默认值，select 时不要它的列
const Node = struct { id: i64, parent_id: ?i64, label: []const u8, children: []const @This() = &.{} };

fn labels(nodes: []const Node, arena: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (nodes, 0..) |n, k| {
        if (k > 0) try out.appendSlice(arena, " ");
        try out.appendSlice(arena, n.label);
        if (n.children.len > 0) try out.print(arena, "[{s}]", .{try labels(n.children, arena)});
    }
    return out.items;
}

// tree.test.ts:41 toTree：按 id 与 parent 把行挂到父节点下；父节点不在结果里的是根；节点是 select 的形状
test "toTree：按 id / 父 id 拼成树，父节点不在结果里的是根，节点是 select 的形状" {
    var env = try depts();
    defer env.deinit();
    const tree = try chain.from(Dept).orderBy(.{d.id}).select(Node, .{ .label = d.name }).toTree(env.db, env.arena(), .{ .id = .id, .parent = .parent_id });
    try expectEqualStrings("总部[研发[前端] 销售] 子公司", try labels(tree, env.arena()));
}

// tree.test.ts:61 只查出一部分时，父节点不在结果里的行当作根；children 的名字可以换
test "toTree：只查出一部分时父节点不在的是根，子节点字段的名字可以换" {
    var env = try depts();
    defer env.deinit();
    const Item = struct { id: i64, parent_id: ?i64, name: []const u8, items: []const @This() = &.{} };
    const tree = try chain.from(Dept).where(.{d.id.in(.{ 2, 4 })}).select(Item, .{}).toTree(env.db, env.arena(), .{ .id = .id, .parent = .parent_id, .children = .items });
    try expectEqual(1, tree.len);
    try expectEqualStrings("研发", tree[0].name);
    try expectEqualStrings("前端", tree[0].items[0].name);
}

// tree.test.ts:71 行里有环时报错，列出环上的编号
test "toTree：行里有环时是 error.TreeCycle" {
    var env = try depts();
    defer env.deinit();
    try env.exec("INSERT INTO t_dept VALUES (6, 7, '环 A'), (7, 6, '环 B')");
    try std.testing.expectError(error.TreeCycle, chain.from(Dept).select(Node, .{ .label = d.name }).toTree(env.db, env.arena(), .{ .id = .id, .parent = .parent_id }));
}

// suite.ts:3419 walks a self-referencing tree: descendantsOf, ancestorsOf and toTree
test "自关联的树：取下级再拼成树，取上级" {
    var env = try depts();
    defer env.deinit();
    const tree = try chain.descendantsOf(Dept, 1, .{ .self = true }).orderBy(.{d.id}).select(Node, .{ .label = d.name }).toTree(env.db, env.arena(), .{ .id = .id, .parent = .parent_id });
    try expectEqualStrings("总部[研发[前端] 销售]", try labels(tree, env.arena()));
    try expectNames(&.{ "总部", "研发" }, try chain.ancestorsOf(Dept, 4, .{}).orderBy(.{d.id}).select(Name, .{}).toList(env.db, env.arena()));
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
