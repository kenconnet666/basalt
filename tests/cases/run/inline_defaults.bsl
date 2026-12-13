// 贴进来的 inline fn 也能有默认参数（以前要全写）：没给的用默认值，#src() 是调用处；尾随块交给按位置给完以后的下一个参数（Fn），
// 再后面的用默认值（std.core.ui_state 的 memo(a, deps, || f(x)) 后面是 at: Src = #src()）
// #output: n=1 line 17 | m=2 line 19
// #output: x x x | y y
import builtin;
import std.core.io;

inline fn tagged(x: u32, label: []const u8 = "n", at: builtin.Src = #src()) void {
    io.print($"{label}={x} line {at.line}");
}

inline fn times(body: Fn() void, n: u32 = 3) void {
    for (0..n) |_| body();
}

pub fn main() void {
    tagged(1);
    io.print(" | ");
    tagged(2, "m");
    io.println("");
    times() || {
        io.print("x ");
    };
    io.print("| ");
    times(|| io.print("y "), 2);
    io.println("");
}
