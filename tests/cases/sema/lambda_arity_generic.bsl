// 泛型函数收的 lambda 参数个数写错：说几个，不说“看不出它给什么”
import std.io;

fn each(xs: []const $T, f: Fn(T) $R) usize {
    var n: usize = 0;
    for x in xs { if (f(x) != 0) n += 1; }
    return n;
}

pub fn main() void {
    const n = each(&[_]u32{ 1, 2 }, |i, x| => x + i); // #error(S010): this lambda takes 2 parameters, but 'each' calls it with 1: 'Fn(T) $R'
    const m = each(&[_]u32{ 1, 2 }, || => 1 as u32); // #error(S010): this lambda takes 0 parameters, but 'each' calls it with 1
    io.println($"{n} {m}");
}
