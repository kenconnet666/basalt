// ?U 上直接问 is .名字：没有值的不是；is .名字 x 顺便取值；局部变量判过就能当有值的用（syntax.md 第 7 节）
// #output: true false false
// #output: false true true
// #output: box 3
// #output: not a box
// #output: not a box
// #output: 5 asked once
// #output: dot
// #output: 4
import std.io;

const Shape = union(enum) { box: i32, dot, line: []const u8 };

fn pick(n: i32) ?Shape {
    return switch (n) { 0 => .{ .box = 3 }, 1 => .dot, else => null };
}

var asked: i32 = 0;

fn ask() ?Shape {
    asked += 1;
    return .{ .box = 5 };
}

fn walk(n: i32, on: Fn(i32) i32) i32 {
    return on(n);
}

pub fn main() void {
    const a = pick(0);
    const b = pick(1);
    const c = pick(2);
    io.println($"{a is .box} {b is .box} {c is .box}");
    io.println($"{a is not .box} {b is not .box} {c is not .box}");
    for x in [_]?Shape{ a, b, c } {
        if (x is .box n) io.println($"box {n}") else io.println("not a box");
    }
    if (ask() is .box n and n > 4) io.println($"{n} {if (asked == 1) "asked once" else "again"}");
    if (b is .dot) io.println(#tag_name(b)); // 判过了：b 就是 Shape
    // lambda 的参数是函数类型：竖线是参数写完了，不是“几种之一”
    const twice = |f: *fn (i32) i32| => f(f(1));
    const each = |f: Fn(i32) i32, n: i32| => walk(n, f);
    io.println($"{twice(|x| => x * 2) + each(|x| => x - 1, 1)}");
}
