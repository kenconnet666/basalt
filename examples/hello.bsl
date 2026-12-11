// 第一个 basalt 程序。调试信息测试（tests/debug/debug.py）按这里的行号下断点，改动要同步改那边
import std.core.io;

fn add(a: i32, b: i32) i32 {
    return a + b;
}

pub fn main() void {
    const name = "basalt";
    var total: i32 = 0;
    for (0..5) |i| {
        total = add(total, i as i32);
    }
    io.println($"hello, {name}: {total}");
}
