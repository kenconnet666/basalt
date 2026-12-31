// 给附加用的：一直转，等调试器把 stop 改成 true 才走到头
import std.io;
import std.thread;

var stop = false;

@inline(.never)
fn tick(n: u32) u32 {
    const twice = n * 2;
    return twice + 1;
}

pub fn main() void {
    io.println("ready");
    io.stdout().flush() catch {};
    const asked: *volatile bool = &stop; // 每次都真的去读：改它的是外面的调试器
    var n: u32 = 1;
    var sum: u32 = 0;
    while (!asked.*) : (n +%= 1) {
        sum +%= tick(n);
        thread.sleep(.from_ms(1));
    }
    io.println($"left on its own, went around: {n > 1 and sum != 0}");
}
