// 泛型的类型后面也能从别的值抄起：Pair(f32){ ..p, .b = 7 }（2027-01-02 以前把 { .. 当成了漏写括号的回调）
// #output: 9 5 3 | 1 7 | 0 | same
import std.io;

const Plain = struct { a: i32 = 1, b: i32 = 2, c: i32 = 3 };
const Pair(T: type) = struct { a: T, b: T };

pub fn main() void {
    const x = Plain{ .b = 5 };
    const y = Plain{ ..x, .a = 9 };
    const p = Pair(f32){ .a = 1, .b = 2 };
    const q = Pair(f32){ ..p, .b = 7 };
    const all = [_]Plain{ x, Plain{ ..y, .c = 0 } };
    io.print($"{y.a} {y.b} {y.c} | {q.a} {q.b} | {all[1].c} | ");
    if (Pair(f32){ ..q }.b == 7) io.println("same");
}
