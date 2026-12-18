// 载荷是浮点的可选值、错误联合（?f64、!f32）：basalt 之间按一对传——浮点那格走 xmm、另一格走整数寄存器（SysV 各数各的，
// Win64 按位置），返回在 xmm0 和 rax；参数多到放栈上的也对（两个后端都走这些函数）
// #output: half 2.5 none -1
// #output: parse 1.5 err 7
// #output: pass 3.25 0
// #output: many 49.5
// #output: f32 0.75
import std.io;

fn half(x: f64) ?f64 {
    if (x < 0) return null;
    return x / 2;
}

fn parse(x: f32) !f32 {
    if (x < 0) return error.negative;
    return x * 3;
}

fn or_zero(v: ?f64) f64 {
    return v ?? 0;
}

// 浮点、整数、可选值混着传：后面的几个放到栈上
fn many(a: ?f64, n: i32, b: ?f64, c: f64, m: i64, d: ?f64, e: ?f64, f: ?f64, g: ?f64, h: ?f64, k: ?f64, last: i32) f64 {
    var s: f64 = c + (n as f64) + (m as f64) + (last as f64);
    const vs: [8]?f64 = .{ a, b, d, e, f, g, h, k };
    for v in vs {
        s += v ?? 100;
    }
    return s;
}

fn quarter(x: f32) ?f32 {
    return x / 4;
}

pub fn main() void {
    io.println($"half {half(5).!} none {half(-1) ?? -1}");
    const p = parse(0.5) catch 7;
    const q = parse(-1) catch 7;
    io.println($"parse {p} err {q}");
    io.println($"pass {or_zero(half(6.5))} {or_zero(null)}");
    io.println($"many {many(1.0, 2, 1.5, 2.0, 3, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 1)}");
    io.println($"f32 {quarter(3).!}");
}
