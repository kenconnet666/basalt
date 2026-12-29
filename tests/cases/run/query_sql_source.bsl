// 查询在“SQL 数据源”上（类型带 Entity 和 run_query）：不展开成循环，where / order_by / select 翻成节点树字面量、外面的变量按参数交给 run_query；
// 结果类型从 select 推（这里是匿名结构体）。数据源在这里是个桩：只数节点、记参数，真正的翻译在 basalt-query
// #output: nodes=15 params=2 wheres=1 orders=1 select=2 | 21 ada | asc asc desc | nodes=6 exists=1 | float params=0 lits=2.5 -3.5
// #output: native md5($1) used=1 | native $1 || $3 used=101 | native replace($1, $3, $4) used=1011 params=1
// #output: native md5($1) used=1 params=1
// #output: wheres=1 params=1
// #output: native sha($1) used=1 params=1 here
import std.io;
import std.core.mem;
import ._modules.sql_fns;

const Kind = enum { var_, field, int, float_lit, text, boolean, null_, param, bin, not, is_null, is_not_null, contains, starts_with, ends_with, exists, count, native };
const Op = enum { eq, ne, lt, le, gt, ge, and_, or_, add, sub, mul, div };
const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, f: f64 = 0, s: []const u8 = "", op: Op = .eq, sql: SqlFn = .{}, args: []const u32 = &.{} };
const OrderTerm = struct { node: u32, desc: bool = false };
const Tree = struct { nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const OrderTerm, select: []const u32 };

const SqlFn = struct { any: []const u8 = "" };

// 带 @SqlFn 的函数按模板翻成 native 节点：args 是节点号 + 1，模板没用到的参数记 0（分配器这种不翻）
@SqlFn(.{ .any = "md5($1)" })
fn md5(s: []const u8) []const u8 {
    return s;
}

@SqlFn(.{ .any = "$1 || $3" })
fn glue(a: []const u8, skipped: i32, b: []const u8) []const u8 {
    _ = skipped;
    return if (a.len != 0) a else b;
}

// 数据源的 Methods：标准库同名的字符串方法怎么写（$1 是接收者）
const StrMethods = struct {
    @SqlFn(.{ .any = "replace($1, $3, $4)" })
    pub fn replace(s: []const u8, a: mem.Allocator, from: []const u8, to: []const u8) []const u8 {
        _ = a;
        _ = from;
        _ = to;
        return s;
    }
};

const Person = struct { id: i64, name: []const u8, age: ?i32 };

fn Stub(E: type) type {
    return struct {
        pub const Entity = E;
        pub const Methods = StrMethods;
        // 源自己的方法：叫什么都行，返回的还是源就能接着写链
        pub fn renamed(self: *const Stub(E), name: []const u8) Stub(E) {
            _ = name;
            return self.*;
        }
        pub fn param(self: Stub(E), v: $T) i64 {
            _ = self;
            if (comptime T == []const u8) return v.len as i64;
            return v as i64;
        }
        pub fn run_query(self: Stub(E), tree: Tree, params: []const i64, f: Fn(E) $R) Report(R) {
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
    const word: []const u8 = "ada";
    const q = people.where(|p| => p.age >= min_age and p.id < limit).order_by_desc(|p| => p.name).select(|p| => .{ .name = p.name, .age = p.age });
    io.print($"nodes={q.tree.nodes.len} params={q.params.len} wheres={q.tree.wheres.len} orders={q.tree.orders.len} select={q.tree.select.len} | {q.params[0]} ada | ");
    // 排序一次写几个键（同 group_by 的写法），后面照样接 then_by
    const q1 = people.order_by(|p| => .{ p.name, p.age }).then_by_desc(|p| => p.id).select(|p| => p);
    for o in q1.tree.orders { io.print(if (o.desc) "desc " else "asc "); }
    io.print("| ");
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
    const a = mem.c_allocator();
    show(people.where(|p| => md5(p.name) == "x").select(|p| => p).tree);
    io.print(" | ");
    show(people.where(|p| => glue(p.name, 7, "!") == "x").select(|p| => p).tree);
    io.print(" | ");
    const q4 = people.where(|p| => p.name.replace(a, "a", "b") == "x" and p.id < limit).select(|p| => p);
    show(q4.tree);
    io.println($" params={q4.params.len}");
    // 参数里没有列也交给库里算（不在内存里跑占位的体）
    const q5 = people.where(|p| => p.name == md5(word)).select(|p| => p);
    show(q5.tree);
    io.println($" params={q5.params.len}");
    const q6 = people.renamed("t2").where(|p| => p.id < limit).select(|p| => p);
    io.println($"wheres={q6.tree.wheres.len} params={q6.params.len}");
    // 贴进来的函数体里调的函数在它自己的文件里查：这里同名的 digest 是另一个
    const q7 = people.where(|p| => sql_fns.has_digest(p, word)).select(|p| => p);
    show(q7.tree);
    io.println($" params={q7.params.len} {digest("here")}");
}

fn digest(s: []const u8) []const u8 {
    return s;
}

fn show(t: Tree) void {
    for nd in t.nodes {
        if (nd.kind != .native) continue;
        io.print($"native {nd.sql.any} used=");
        for x in nd.args { io.print(if (x != 0) "1" else "0"); }
    }
}
