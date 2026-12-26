// 存了非空的值以后当非空用（同 TypeScript），到下次可能存空的为止；字段也是（syntax.md 第 8 节）
// defer 的体到离开时才跑：那时变量又成了空的，取的时候查出来、说清楚（以前直接崩）
// #output: 1 3 9 9 none
// #output: 5 2
// #output: checked for null
// #exit: 101
import std.io;

const Node = struct { n: u32, next: ?*Node = null };

fn pick(a: *Node, b: *Node, on: bool) u32 {
    var p: ?*Node = null;
    p = a;
    const first = p.n; // 刚存的
    if (on) p = b;
    const second = if (p == null) 0 else p.n;
    p = b.next;
    return first * 10 + second + (if (p) |x| x.n else 0);
}

fn link(a: *Node, b: *Node) u32 {
    a.next = b;
    const n = a.next.n; // 字段路径
    a.next.n += 4;
    return n;
}

fn best(xs: []const u32) ?u32 {
    var top: ?u32 = null;
    for x in xs {
        if (top == null) {
            top = x;
            io.print($"{top + 0} ");
            continue;
        }
        if (x > top) top = x;
    }
    return top;
}

fn late(start: ?*Node) void {
    var p = start;
    if (p == null) return;
    defer io.println($"never {p.n}");
    p = null;
}

pub fn main() void {
    var b = Node{ .n = 3 };
    var a = Node{ .n = 1 };
    const got = best(&.{ 1, 3, 2 });
    io.println($"{got ?? 0} {best(&.{9}) ?? 0} {if (best(&.{})) |_| "some" else "none"}");
    _ = pick(&a, &b, true);
    a.n = link(&a, &b) + 2;
    io.println($"{a.n} {b.n - 5}");
    late(&a);
}
