// 窄整数的运算按原来的位宽回绕（C 先提升成 int，生成的 C 截回来）；有符号的 i8 同样
// #output: 250 + 10 = 4
// #output: 3 - 5 = 254
// #output: 16 * 20 = 64
// #output: i8: 127 + 1 = -128
import std.io;

pub fn main() void {
    const a: u8 = 250;
    const b: u8 = 10;
    const c: u8 = a +% b;
    io.println($"250 + 10 = {c}");
    const d: u8 = 3;
    const e: u8 = d -% 5;
    io.println($"3 - 5 = {e}");
    const f: u8 = 16;
    io.println($"16 * 20 = {f *% 20}");
    var g: i8 = 127;
    g +%= 1;
    io.println($"i8: 127 + 1 = {g}");
}
