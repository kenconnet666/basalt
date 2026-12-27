// 编译期的参数是函数：体里直接调它；给有名字的函数、没有捕获的 lambda；类型函数的参数一样
// #output: 9 4 10 70 7
// #output: 41
import std.io;

fn call(comptime f: *const fn (i32) i32, x: i32) i32 {
    return f(x) + 1;
}

fn Hold(comptime f: *const fn () i32) type {
    return struct {
        pub fn go() i32 {
            return f() * 10;
        }
    };
}

fn one() i32 {
    return 1;
}

fn twice(x: i32) i32 {
    return x * 2;
}

fn add(comptime n: i32, x: i32) i32 {
    return n + x;
}

pub fn main() void {
    io.println($"{call(twice, 4)} {call(|x| => x - 1, 4)} {Hold(one).go()} {Hold(|| => 7).go()} {add(3, 4)}");
    const k = comptime call(twice, 20);
    io.println($"{k}");
}
