// x is T name：判断同时取名字（syntax.md 第 9 节），可空值和联合都可以
// #output: opt 3
// #output: none
// #output: loop 2 1
// #output: union num 7
// #output: union other
// #output: narrowed 5
import std.io;

const S = struct { v: u32 };

fn find(x: u32) ?S {
    if (x == 0) return null;
    return .{ .v = x };
}

fn pick(x: u32) u32 | bool {
    if (x > 0) return x;
    return false;
}

fn show(x: u32) void {
    if (find(x) is S s) {
        io.println($"opt {s.v}");
    } else {
        io.println("none");
    }
}

fn down(n: u32) ?u32 {
    if (n == 0) return null;
    return n;
}

fn narrowed(x: u32) void {
    const s = find(x);
    if (s == null) return;
    io.println($"narrowed {s.v}");
}

pub fn main() void {
    show(3);
    show(0);
    io.print("loop");
    var n: u32 = 2;
    while (down(n) is u32 k) {
        io.print($" {k}");
        n -= 1;
    }
    io.println("");
    if (pick(7) is u32 v) io.println($"union num {v}");
    if (pick(0) is u32 v) {
        io.println($"union num {v}");
    } else {
        io.println("union other");
    }
    narrowed(5);
}
