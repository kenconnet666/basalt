// while 的条件判过空：循环体里到给它赋值之前都当判过（syntax.md 第 9.1 节）
// #output: depth 3 found 2
// #output: sum 6
import std.io;

const Node = struct { parent: ?*Node, value: u32 };

fn depth(start: ?*Node) u32 {
    var p = start;
    var n: u32 = 0;
    while (p != null) {
        n += 1;
        p = p.parent; // 赋值以前 p 当 *Node 用
    }
    return n;
}

fn find(start: ?*Node, want: u32) u32 {
    var p = start;
    var steps: u32 = 0;
    while (p != null and p.value != want) {
        steps += 1;
        p = p.parent;
    }
    return steps;
}

fn sum(start: ?*Node) u32 {
    var p = start;
    var total: u32 = 0;
    while (p != null) : (total += 0) {
        total += p.value;
        p = p.parent;
    }
    return total;
}

pub fn main() void {
    var c = Node{ .parent = null, .value = 3 };
    var b = Node{ .parent = &c, .value = 2 };
    var a = Node{ .parent = &b, .value = 1 };
    io.println($"depth {depth(&a)} found {find(&a, 3)}");
    io.println($"sum {sum(&a)}");
}
