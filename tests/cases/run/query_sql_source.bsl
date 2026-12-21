// 查询在“SQL 数据源”上（类型带 Entity 和 run_query）：不展开成循环，where / orderby / select 翻成节点树字面量、外面的变量按参数交给 run_query；
// 结果类型从 select 推（这里是匿名结构体）。数据源在这里是个桩：只数节点、记参数，真正的翻译在 basalt-query
// #output: nodes=15 params=2 wheres=1 orders=1 select=2 | 21 ada | nodes=6 exists=1 | float params=0 lits=2.5 -3.5
import std.io;

const Kind = enum { var_, field, int, float_lit, text, boolean, null_, param, bin, not, is_null, is_not_null, contains, starts_with, ends_with, exists, count };
const Op = enum { eq, ne, lt, le, gt, ge, and_, or_, add, sub, mul, div };
const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, f: f64 = 0, s: []const u8 = "", op: Op = .eq };
const OrderTerm = struct { node: u32, desc: bool = false };
const Tree = struct { nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const OrderTerm, select: []const u32 };

const Person = struct { id: i64, name: []const u8, age: ?i32 };

fn Stub(E: type) type {
    return struct {
        pub const Entity = E;
        pub fn param(self: *const Stub(E), v: $T) i64 {
            _ = self;
            return v as i64;
        }
        pub fn run_query(self: *const Stub(E), tree: Tree, params: []const i64, f: Fn(E) $R) Report(R) {
            _ = self;
            _ = f;
            return .{ .tree = tree, .params = params };
        }
    };
}

fn Report(R: type) type {
    return struct {
        tree: Tree,
        params: []const i64,
        pub const Row = R;
    };
}

pub fn main() void {
    const people = Stub(Person){};
    const min_age: i32 = 21;
    const limit: i64 = 5;
    const q = people.where(|p| => p.age >= min_age and p.id < limit).order_by_desc(|p| => p.name).select(|p| => .{ .name = p.name, .age = p.age });
    io.print($"nodes={q.tree.nodes.len} params={q.params.len} wheres={q.tree.wheres.len} orders={q.tree.orders.len} select={q.tree.select.len} | {q.params[0]} ada | ");
    // u.posts.any(|t| => t.id == 1)：一对多的相关子查询，lambda 的参数是内层的范围变量
    const q2 = people.where(|p| => p.posts.any(|t| => t.id == 1)).select(|p| => p);
    var exists: usize = 0;
    for n in q2.tree.nodes {
        if (n.kind == .exists) exists += 1;
    }
    io.print($"nodes={q2.tree.nodes.len} exists={exists} | ");
    // 浮点字面量是 float_lit 节点（直接写进 SQL，不当参数）；负的同样
    const q3 = people.where(|p| => p.id > 2.5 and p.id > -3.5).select(|p| => p);
    io.print($"float params={q3.params.len} lits=");
    var sep = false;
    for nd in q3.tree.nodes {
        if (nd.kind != .float_lit) continue;
        if (sep) io.print(" ");
        io.print($"{nd.f}");
        sep = true;
    }
    io.println("");
}
