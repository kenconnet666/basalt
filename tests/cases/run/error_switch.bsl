// 推断出的种类齐了的 switch 不写 else，运行时照常走到各分支
// #output: 2 1 9 3
import std.io;

fn parse(n: i32) !i32 {
    if (n < 0) return error.negative;
    if (n == 0) return error.empty;
    return n;
}

fn forward(n: i32) !i32 {
    return try parse(n);
}

fn show(n: i32) i32 {
    return forward(n) catch |e| switch (e) {
        error.negative => return 1,
        error.empty => return 2,
    };
}

pub fn main() void {
    io.println($"{show(0)} {show(-1)} {show(9)} {show(3)}");
}
