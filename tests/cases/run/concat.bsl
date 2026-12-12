// a ++ b：编译期拼字符串和数组（syntax.md 第 8 节）：两边都要编译期就知道，结果是常量（运行时拼用 fmt / List）
// #output: hello, world! 17
// #output: 1 2 3 4 5 (5)
import std.core.io;

const greeting = "hello, " ++ "world";
const banner = greeting ++ "!";
const lows = [_]u32{ 1, 2 };
const all = lows ++ [_]u32{ 3, 4, 5 };

pub fn main() void {
    io.println($"{banner} {banner.len + 4}");
    for (all) |x| io.print($"{x} ");
    io.println($"({all.len})");
}
