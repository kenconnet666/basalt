// 整数 as 枚举：常量在编译期查，不是常量的 debug 档查是不是一个成员的值
// #exit: 101
// #output: green
// #output: panic: the integer is not a value of the enum ('as' to an enum)
// #output: at tests/cases/run/enum_cast.bsl:10
import std.io;

const Color = enum(u8) { red = 1, green = 2, blue = 4 };

fn color(n: u32) Color { return n as Color; }

pub fn main() void {
    if (color(2) == .green) io.println("green");
    _ = color(3);
}
