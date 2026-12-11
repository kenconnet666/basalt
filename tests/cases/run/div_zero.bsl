// 整数除以 0：所有档都查，panic 打出 .bsl 里的位置，退出码 101
// #exit: 101
// #output: panic: division by zero
// #output: at tests/cases/run/div_zero.bsl:9
// #release
import std.core.io;

fn div(a: i32, b: i32) i32 {
    return a / b;
}

pub fn main() void {
    const q = div(7, 0);
    io.print($"{q}");
}
