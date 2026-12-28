// #panic($"… {v}")：停下的时候写进固定的一小块，不分配；洞都是编译期知道的还是一个常量；太长的截掉
// #exit: 101
// #output: port 80
// #output: panic: bad port 70000 of [1, 2, 3], half 0.50, odd

import std.io;

fn half(n: i32) !i32 {
    if (n % 2 != 0) return error.odd;
    return n / 2;
}

fn open(port: u32, xs: []const i32) void {
    if (port > 65535) {
        const e = if (half(3)) |_| error.fine else |e| e;
        #panic($"bad port {port} of {xs:?}, half {0.5 as f64:.2}, {e}");
    }
    io.println($"port {port}");
}

pub fn main() void {
    open(80, &.{});
    open(70000, &.{ 1, 2, 3 });
}
