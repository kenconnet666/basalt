// 递归和循环的斐波那契：函数调用、if、while 带"下一轮"、整数运算
// #output: fib(10) = 55
// #output: fib_loop(50) = 12586269025
// #release
import std.core.io;

fn fib(n: u32) u32 {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}

fn fib_loop(n: u32) u64 {
    var a: u64 = 0;
    var b: u64 = 1;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const next = a + b;
        a = b;
        b = next;
    }
    return a;
}

pub fn main() void {
    io.println($"fib(10) = {fib(10)}");
    io.println($"fib_loop(50) = {fib_loop(50)}");
}
