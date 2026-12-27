// for 的头里直接写 if … else …：后面的花括号是循环体，不是接在最后那个调用上的回调、字面量
// #output: 1 2 3
// #output: 7 8
// #output: 5
// #output: 9 9
import std.io;

const small = [_]i32{ 1, 2, 3 };
const big = [_]i32{ 7, 8 };

fn pick(xs: []const i32) []const i32 {
    return xs;
}

fn show(first: bool) void {
    for x in if (first) pick(&small) else pick(&big) {
        io.print($"{x} ");
    }
    io.println("");
}

pub fn main() void {
    show(true);
    show(false);
    const k: u32 = 2;
    for x in if (k == 0) small[0..] else if (k == 1) big[0..] else [_]i32{5} { io.println($"{x}"); }
    switch (if (k > 1) k else 0) { // switch 的头同样
        2 => io.println("9 9"),
        else => {}
    }
}
