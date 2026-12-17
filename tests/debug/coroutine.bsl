// 有栈的生成器的调试（tests/debug/debug.py 的 coroutine_debug）：两个生成器交错着跑，停在体里看形参、跨让出的局部变量，
// 调用栈从体一直到协程的入口；release 档经完整的 ThinLTO 链接也要能跑
import std.io;
import std.core.co;

fn pairs(y: *co.Yielder(u32), seed: u32) !void {
    var current = seed + 1;
    try y.put(current);
    current += 10;
    try y.put(current);
}

pub fn main() void {
    var a = co.generator(u32, .{}, pairs, .{41 as u32});
    var b = co.generator(u32, .{}, pairs, .{100 as u32});
    var sum: u32 = 0;
    for _ in [0..2) {
        sum += a.next() ?? 0;
        sum += b.next() ?? 0;
    }
    _ = a.next();
    _ = b.next();
    a.deinit();
    b.deinit();
    io.println($"sum {sum}");
}
