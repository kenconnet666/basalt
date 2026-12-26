// 写了类型的 lambda 能自己调自己：遍历树、递归的式子；和外面的变量一起捕获；套在别的 lambda 里也行（syntax.md 第 13.2 节）
// #output: 10 depth 3
// #output: 55
// #output: 1 2 3 4
// #output: 6
import std.io;

const Tree = struct { v: i32, kids: []const Tree = &.{} };

fn each(xs: []const Tree, f: Fn(*const Tree) void) void {
    for *x in xs { f(x); }
}

pub fn main() void {
    const t = Tree{ .v = 1, .kids = &.{ .{ .v = 2 }, .{ .v = 3, .kids = &.{.{ .v = 4 }} } } };
    var sum: i32 = 0;
    var deepest: i32 = 0;
    const walk: Fn(*const Tree, i32) void = |x, depth| => {
        sum += x.v;
        deepest = #max(deepest, depth);
        for *k in x.kids { walk(k, depth + 1); }
    };
    walk(&t, 1);
    io.println($"{sum} depth {deepest}");
    const fib: Fn(i32) i32 = |n| => if (n < 2) n else fib(n - 1) + fib(n - 2);
    io.println($"{fib(10)}");
    var first = true;
    const show: Fn(*const Tree) void = |x| => { // 经另一个 lambda 再调到自己
        io.print($"{if (first) "" else " "}{x.v}");
        first = false;
        each(x.kids, |k| => show(k));
    };
    show(&t);
    io.println("");
    var count: Fn(i32) i32 = |n| => if (n == 0) 0 else n + count(n - 1);
    io.println($"{count(3)}");
    count = |n| => n;
}
