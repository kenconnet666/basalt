// 有符号和无符号的溢出是非法行为：debug 档 panic，打出 .bsl 里的位置，退出码 101（release 档是 nsw / nuw，不查；要回绕写 +%）
// #exit: 101
// #output: panic: integer overflow
// #output: at tests/cases/run/overflow.bsl:10
import std.core.io;

fn grow(x: i32) i32 {
    var y = x;
    y +%= 1; // 回绕：不 panic
    return y + 2147483647;
}

pub fn main() void {
    io.println($"{grow(-1)}");
    io.println($"{grow(1)}");
}
