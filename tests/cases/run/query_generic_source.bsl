// 泛型函数里的链：第一个实例的 S 是 SQL 数据源（拼成查询），第二个是自己带 where 的普通类型（照方法调用）——
// 改写不动语法树，几个实例互不影响
// #output: tree 4, plain 2
import std.io;

const Kind = enum { var_, field, int, bin };
const Op = enum { eq, gt };
const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, s: []const u8 = "", op: Op = .eq };
const Order = struct { node: u32, desc: bool = false };
const Tree = struct { nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const Order, select: []const u32 };

const Item = struct { id: i64 };

const Table = struct {
    pub const Entity = Item;

    pub fn param(self: *const Table, v: i64) i64 {
        _ = self;
        return v;
    }

    pub fn run_query(self: *const Table, tree: Tree, params: []const i64, f: Fn(Item) $R) Report(R) {
        _ = self;
        _ = params;
        _ = f;
        return .{ .size = tree.nodes.len };
    }
};

fn Report(R: type) type {
    return struct {
        size: usize,
        pub const Row = R;
    };
}

const Plain = struct {
    items: []const Item,
    size: usize = 0,

    pub fn where(self: *const Plain, f: Fn(Item) bool) Plain {
        var n: usize = 0;
        for x in self.items {
            if (f(x)) n += 1;
        }
        return .{ .items = self.items, .size = n };
    }
};

fn matching(source: $S) usize {
    return source.where(|x| => x.id > 1).size;
}

pub fn main() void {
    const plain = Plain{ .items = &.{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } } };
    io.println($"tree {matching(Table{})}, plain {matching(plain)}");
}
