// 下标越界：debug 档 panic，打出下标、长度和 .bsl 里的位置，还有调用栈（Windows 读 PDB、Linux 读 DWARF，两个平台打出来一样）
// #exit: 101
// #output: panic: index 5 is out of bounds for length 3
// #output: at tests/cases/run/index_oob.bsl:14
// #output: stack trace:
// #output: #0 index_oob.main
// #output: index_oob.bsl:14
// #output: #1 main
import std.io;

pub fn main() void {
    const xs: [3]i32 = .{ 1, 2, 3 };
    var i: usize = 5;
    io.print($"{xs[i]}");
    i = 0;
}
// #not: wasm32（wasm 上没有调用栈、栈的保护页；放在最后：上面的行号不变，输出里要对行号）
