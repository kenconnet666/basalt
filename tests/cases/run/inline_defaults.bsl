// 默认值和 #src() 的调用点。
// 普通 lambda 后面的可选实参也可以省略。
// #output: n=1 line 17 | m=2 line 19
// #output: x x x | y y
import builtin;
import std.io;

fn tagged(x: u32, label: []const u8 = "n", at: builtin.Src = #src()) void {
    io.print($"{label}={x} line {at.line}");
}

fn times(body: Fn() void, n: u32 = 3) void {
    for _ in [0..n) { body(); }
}

pub fn main() void {
    tagged(1);
    io.print(" | ");
    tagged(2, "m");
    io.println("");
    times(|| => {
        io.print("x ");
    });
    io.print("| ");
    times(|| => io.print("y "), 2);
    io.println("");
}
