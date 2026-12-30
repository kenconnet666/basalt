// 编译期算的和运行时一样（2026-12-29 随机程序对照翻出来的）：x += f(&x) 先读左边；xs[f()] = y 先定左边在哪、再算右边；
// 整个赋值写进原来的格子，先前取的指针、切片看到的是新的；7 +% (o ?? 5) 的字面量照另一边、不照外面的 as；-0 比 +0 小、绝对值没有符号
// #output: 9031115 9031115
// #output: 4 1 2 6
// #output: 4 1 2 6
// #output: 12
// #output: 8000000000000000 0 0
// #output: 8000000000000000 0 0
import std.io;

const P = struct { a: i32, b: [2]i32 };

fn bump(p: *i32, by: i32) i32 {
    const was = p.*;
    p.* += by;
    return was;
}

fn behind() i32 {
    var xs: [4]i32 = .{ 1, 2, 3, 4 };
    const ys: [4]i32 = .{ 5, 6, 7, 8 };
    const at = &xs[1];
    xs = ys;
    var p = P{ .a = 1, .b = .{ 2, 3 } };
    const b = &p.b[1];
    const a = &p.a;
    p = .{ .a = 10, .b = .{ 20, 30 } };
    b.* += 1;
    var o: ?P = p;
    if (o) |*v| { v.a = 5; o = P{ .a = 6, .b = .{ 7, 8 } }; }
    const cut = xs[1..3];
    xs = .{ 0, 9, 9, 0 };
    return at.* * 1000000 + p.b[1] * 1000 + a.* * 10 + o.!.a + cut[1];
}

fn order() [4]i32 {
    var x: i32 = 1;
    x += bump(&x, 5) + 2; // 1 + (1 + 2)
    var xs: [4]i32 = .{ x, 0, 0, 0 };
    var i: i32 = 1;
    xs[bump(&i, 1) as usize] = i - 1;
    xs[bump(&i, 1) as usize] = i - 1;
    xs[bump(&i, 3) as usize] = i;
    return xs;
}

fn zeros(minus: f64) .{ u64, u64, u64 } {
    return .{ #bit_cast(u64, #min(0.0 as f64, minus)), #bit_cast(u64, #max(minus, 0)), #bit_cast(u64, #abs(minus)) };
}

pub fn main() void {
    const c = comptime behind();
    io.println($"{c} {behind()}");
    for xs in [_][4]i32{ comptime order(), order() } { io.println($"{xs[0]} {xs[1]} {xs[2]} {xs[3]}"); }
    var o: ?i32 = null;
    _ = &o;
    io.println($"{(7 +% (o ?? 5)) as usize}");
    for z in [_].{ u64, u64, u64 }{ comptime zeros(-0.0), zeros(-0.0) } { io.println($"{z.0:x} {z.1:x} {z.2:x}"); }
}
