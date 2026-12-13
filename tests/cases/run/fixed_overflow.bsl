// 定点的乘法溢出：debug 档停（release 档同整数，不查）
// #stage0: skip C++ 版的第 0 级没有 #Fixed
// #exit: 101
// #output: fixed-point overflow
import std.core.io;

pub fn main() void {
    var x: #Fixed(i16, 8) = 100.0;
    _ = &x;
    io.println($"{x * x}");
}
