// for 的区间写明两端：[lo..hi) 不含 hi、[lo..hi] 含 hi、[lo..) 没有上界（长度跟并排的数据源）；??T 是两层可空
// #output: 012 0123 01:a 12:b 3
import std.io;

fn twice(x: ?? i32) ?? i32 {
    return x;
}

pub fn main() void {
    for i in [0..3) { io.print($"{i}"); }
    io.print(" ");
    for i in [0..3] { io.print($"{i}"); }
    io.print(" ");
    const xs = [_][]const u8{ "a", "b" };
    var at: usize = 0;
    for x, i in xs, [0..) {
        io.print($"{i}{i + 1 + at}:{x} ");
        at = 0;
    }
    const nested: ?? i32 = twice(3);
    if (nested == null) return;
    const inner = nested ?? 0;
    io.println($"{inner ?? 0}");
}
