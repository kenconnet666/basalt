// 判过空的字段路径经指针（或者根是 var）：判完到用之间可能被别的代码改掉，检查器看不全——取的时候查一下（等于写了 .!），
// 这时已经没有值了就停下来、打出位置，不会当成里面的值读坏内存
// #exit: 101
// #output: 7
// #output: panic: a value that was checked for null is null now (it was changed after the check)
// #output: at tests/cases/run/narrow_field_changed.bsl:18
import std.io;

const Box = struct { count: ?i32 = null };

fn clear(b: *Box) void {
    b.count = null;
}

fn read(b: *Box, wipe: bool) i32 {
    if (b.count == null) return -1;
    if (wipe) clear(b); // 经另一个函数把它清掉了
    return b.count;
}

pub fn main() void {
    var b = Box{ .count = 7 };
    io.println($"{read(&b, false)}");
    io.println($"{read(&b, true)}");
}
