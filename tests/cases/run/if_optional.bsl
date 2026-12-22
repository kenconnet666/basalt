// if 当值：一支是 ?T、另一支是 T，没有期望的类型时结果是 ?T；先后都行，捕获、指针、else if 也一样
// #output: 1 7 none none
// #output: 5 9 none
// #output: 1 none 3 none
// #output: ptr 3 none
import std.io;

fn half(n: i32) ?i32 {
    return if (n % 2 == 0) n / 2 else null;
}

fn show(v: ?i32) void {
    if (v) |x| io.print($"{x} ") else io.print("none ");
}

pub fn main() void {
    for n in ([_]i32{ 2, 3 }) {
        const a = if (n > 0) half(n) else n; // ?i32 在前
        show(a);
        const b = if (n == 2) n + 5 else half(n); // i32 在前
        show(b);
    }
    io.println("");
    for n in ([_]i32{ 5, 18, 7 }) {
        const c = if (n == 5) n else if (half(n)) |h| h else half(n);
        show(c);
    }
    io.println("");
    for n in ([_]i32{ 1, 2, 3, 4 }) { // 链中间的 null、末尾的字面量
        const d = if (n == 1) n else if (n == 2) null else if (n == 3) 3 else half(n + 1);
        show(d);
    }
    io.println("");
    var x: i32 = 3;
    for on in ([_]bool{ true, false }) {
        const none: ?*i32 = null;
        const p = if (on) &x else none;
        if (p) |q| io.print($"ptr {q.*} ") else io.print("none ");
    }
    io.println("");
}
