// 写了 comptime 的区间，两头真在编译期算：内建、自己的函数都行
// #output: 6 6 10 21
import std.io;

fn steps(comptime n: usize) usize {
    var sum: usize = 0;
    for k in comptime [0 as usize..#ctz(n)) { sum += k + 1; }
    return sum;
}

fn ones(comptime n: usize) usize {
    var sum: usize = 0;
    for k in comptime [0 as u32..#pop_count(n - 1)) { sum += (k as usize) + 1; }
    return sum;
}

fn twice(n: usize) usize { return n * 2; }

fn called(comptime n: usize) usize {
    var sum: usize = 0;
    for k in comptime [n / 2..twice(n) - 1) { sum += k; }
    return sum;
}

pub fn main() void {
    var all: usize = 0;
    for k in comptime [#min(3, 5)..#max(1, 6) + 1) { all += k; }
    io.println($"{steps(8)} {ones(8)} {called(3)} {all + 3}");
}
