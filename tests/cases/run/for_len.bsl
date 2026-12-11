// 几个序列一起的 for 要一样长（syntax.md 第 11 节）：debug 档在循环前查，不一样长就 panic，打出两个长度和 for 的位置
// #exit: 101
// #output: sum = 32
// #output: panic: the sequences of the loop have different lengths (3 and 2)
// #output: at tests/cases/run/for_len.bsl:10
import std.core.io;

fn dot(xs: []const i32, ys: []const i32) i32 {
    var sum: i32 = 0;
    for (xs, ys, 0..) |x, y, i| {
        sum += x * y;
        _ = i;
    }
    return sum;
}

pub fn main() void {
    const a: [3]i32 = .{ 1, 2, 3 };
    const b: [3]i32 = .{ 4, 5, 6 };
    const c: [2]i32 = .{ 7, 8 };
    io.println($"sum = {dot(&a, &b)}");
    io.println($"sum = {dot(&a, &c)}");
}
