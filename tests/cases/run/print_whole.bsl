// io.print / println 一次写完一整行：洞里 try 出去、洞里又打、比缓冲长、和标准错误交替都不丢、次序不变
// #output: a 1 b 2
// #output: inner
// #output: outer 7
// #output: left: odd
// #output: after
// #output: 1500
// #output: done
import std.io;

fn half(n: u32) !u32 {
    if (n % 2 == 1) return error.odd;
    return n / 2;
}

fn show(n: u32) !void {
    io.println($"half {try half(n)}");
}

fn loud() u32 {
    io.println("inner");
    return 7;
}

pub fn main() void {
    io.println($"a {1} b {2}");
    const x = loud();
    io.println($"outer {x}");
    show(3) catch |e| io.println($"left: {#error_name(e)}");
    io.println("after");
    var long: [1500]u8 = undefined;
    for *c in &long { c.* = 'x'; }
    var seen: usize = 0;
    for c in long { if (c == 'x') seen += 1; }
    io.print($"{long[0..0]}");
    io.println($"{seen}");
    io.eprint("");
    io.println("done");
}
