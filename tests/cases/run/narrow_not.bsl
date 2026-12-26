// 判空写在 !( … ) 里也缩小：不成立的那支、提前返回以后 p 就是非空的（同没有 ! 的反过来，syntax.md 第 8 节）
// #output: 7 7 7 7 7
// #output: 0 0 0 0 0
const Node = struct { n: u32 = 0 };

fn both(p: ?*Node, on: bool) u32 {
    if (!(p != null and on)) return 0 else return p.n;
}

fn missing(p: ?*Node) u32 {
    if (!(p == null)) return p.n;
    return 0;
}

fn neither(p: ?*Node, off: bool) u32 {
    if (!(p == null or off)) return p.n;
    return 0;
}

fn early(p: ?*Node, on: bool) u32 {
    if (!(p != null and on)) return 0;
    return p.n;
}

fn as_value(p: ?*Node) u32 {
    return if (!(p != null)) 0 else p.n;
}

pub fn main() void {
    var node = Node{ .n = 7 };
    for p in [_]?*Node{ &node, null } {
        io.println($"{both(p, true)} {missing(p)} {neither(p, false)} {early(p, true)} {as_value(p)}");
    }
}

import std.io;
