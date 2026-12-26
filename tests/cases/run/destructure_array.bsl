// 数组按位置解构（长度写在类型里，个数要对上，_ 不要那一个）：声明、for 和 if 的捕获、lambda 的参数、赋给已有的变量、经指针、套着的、编译期
// #output: area 12
// #output: 1 3
// #output: 0 5
// #output: 2 1
// #output: 30 40
// #output: 1 4
// #output: 7
// #output: 97 98 9
import std.io;

const Box = [4]f32;

fn area(b: Box) f32 {
    const .{ _, _, w, h } = b;
    return w * h;
}

fn maybe(on: bool) ?[2]u8 {
    return if (on) .{ 3, 4 } else null;
}

fn sum(comptime xs: [3]i32) i32 {
    const .{ a, b, c } = xs;
    return a + b + c;
}

fn apply(xs: []const [2]i32, f: Fn([2]i32) i32) i32 {
    var n: i32 = 0;
    for x in xs { n += f(x); }
    return n;
}

pub fn main() void {
    const xs = [_]Box{ .{ 1, 2, 3, 4 }, .{ 0, 0, 5, 6 } };
    io.println($"area {area(xs[0])}");
    for .{ x, _, w, _ } in xs { io.println($"{x} {w}"); }
    var .{ a, b } = [2]i32{ 1, 2 };
    .{ a, b } = .{ b, a };
    io.println($"{a} {b}");
    var pair = [2]i32{ 3, 4 };
    const p = &pair;
    pair[0] = 30;
    pair[1] = 40;
    .{ a, b } = p;
    io.println($"{a} {b}");
    const .{ .{ c, _ }, .{ _, d } } = [2][2]i32{ .{ 1, 2 }, .{ 3, 4 } };
    io.println($"{c} {d}");
    if (maybe(true)) |.{ x, y }| io.println($"{x + y}");
    const .{ first, second } = [2]u8{ 'a', 'b' };
    io.println($"{first} {second} {comptime sum(.{ 2, 3, 4 })}");
    if (apply(&.{ .{ 1, 2 }, .{ 3, 4 } }, |.{ x, y }| => x * y) != 14) #panic("lambda");
}
