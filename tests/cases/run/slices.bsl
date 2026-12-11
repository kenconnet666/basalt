// 切片和数组：for 遍历切片（带下标）、数组切成切片、下标读写、0.. 的区间
// #output: sum = 10
// #output: middle = 5
// #output: 0:9 1:2 2:3 3:4
// #output: count = 3
import std.core.io;

fn sum(xs: []const i32) i64 {
    var total: i64 = 0;
    for (xs) |x| {
        total += x;
    }
    return total;
}

fn count_over(xs: []const i32, limit: i32) usize {
    var n: usize = 0;
    for (0..xs.len) |i| {
        if (xs[i] > limit) n += 1;
    }
    return n;
}

pub fn main() void {
    var a: [4]i32 = .{ 1, 2, 3, 4 };
    io.println($"sum = {sum(&a)}");
    io.println($"middle = {sum(a[1..3])}");
    a[0] = 9;
    const s: []i32 = a[0..];
    for (s, 0..) |x, i| {
        if (i > 0) io.print(" ");
        io.print($"{i}:{x}");
    }
    io.println("");
    io.println($"count = {count_over(s, 2)}");
}
