// 泛型函数收的 lambda 参数个数写错：说几个，不说“看不出它给什么”
import std.io;

fn each(xs: []const $T, f: Fn(T) $R) usize {
    var n: usize = 0;
    for x in xs { if (f(x) != 0) n += 1; }
    return n;
}

fn each_at(xs: []const $T, f: Fn(T, usize) $R) usize {
    var n: usize = 0;
    for x, i in xs, [0..) { if (f(x, i) != 0) n += 1; }
    return n;
}

const Box = struct {
    n: u32,
    fn map(self: Box, f: Fn(u32) $R) R { return f(self.n); }
    fn map_at(self: Box, f: Fn(u32, usize) $R) R { return f(self.n, 0); }
};

pub fn main() void {
    const n = each(&[_]u32{ 1, 2 }, |i, x| => x + i); // #error(S010): this lambda takes 2 parameters, but 'each' calls it with 1: 'Fn(T) $R'; 'each_at' calls it with 2
    const m = each(&[_]u32{ 1, 2 }, || => 1 as u32); // #error(S010): this lambda takes 0 parameters, but 'each' calls it with 1
    const r = Box{ .n = 1 }.map(|x, i| => x + i as u32); // #error(S010): 'map_at' calls it with 2
    io.println($"{r} {n} {m} {each_at(&[_]u32{ 1, 2 }, |x, i| => x + i as u32)}");
}
