// 类型经指针互相引用、中间隔着泛型的实例（解释器、语法树常见的样子）：泛型的类型实参只要类型对象，还没解析的只建对象、
// 等外面的声明解析完再解析字段——别名写在前面（const Env = HashMap(…, Value)）也不误报 S015（plan.md “指针指向的类型按需解析”）。
// 泛型函数前面显式给的类型参数，后面参数的类型能用（mem.dupe(a, []const u8, &.{ … })：&.{ … } 照 []const []const u8 查）
// #output: expr 7 true 3 | scope 1 | dupe 2 x y
import std.core.io;
import std.core.mem;
import std.core.collections.{HashMap, List};

const Env = HashMap([]const u8, Value);
const Scope = struct {
    vars: Env = .{},
    parent: ?*Scope = null,
    nodes: List(Node) = .{},
};
const Node = struct {
    kids: List(*Node) = .{},
    scope: ?*Scope = null,
    v: Value,
};
const Value = union(enum) {
    int: i64,
    expr: *Expr,
    list: List(Value),
};
const Expr = struct {
    env: ?*Env,
    scope: ?*Scope,
    n: i64,
};

pub fn main() void {
    const a = mem.c_allocator();
    var root = Scope{};
    defer root.vars.deinit(a);
    defer root.nodes.deinit(a);
    var e = Expr{ .env = &root.vars, .scope = &root, .n = 7 };
    root.vars.put(a, "x", Value{ .int = 3 }) catch return;
    root.nodes.push(a, Node{ .v = .{ .expr = &e } }) catch return;
    const v = root.nodes.items[0].v;
    switch (v) {
        .expr => |x| {
            const got = x.env.?.get("x").?;
            io.print($"expr {x.n} {x.scope.? == &root} {got.int}");
        },
        else => {},
    }
    io.print($" | scope {root.nodes.items.len}");
    const name: []const u8 = "x";
    const xs = mem.dupe(a, []const u8, &.{ name, "y" }) catch return;
    defer mem.free(a, xs);
    io.println($" | dupe {xs.len} {xs[0]} {xs[1]}");
}
