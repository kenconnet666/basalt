// 十进制溢出：debug、release 两档都停（syntax.md 第 2 节）
// #stage0: skip C++ 版的第 0 级不认 d64
// #exit: 101
// #output: decimal overflow
import std.core.io;

pub fn main() void {
    var x: d64 = 9999999999999999;
    _ = &x;
    io.println($"{x * 10}");
}
