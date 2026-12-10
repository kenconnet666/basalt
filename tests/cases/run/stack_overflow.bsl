// 真崩溃（std.md 第 0.1 节）：栈溢出时崩溃处理打出是什么和调用栈（落在 .bsl 的行上），退出码 102
// #exit: 102
// #output: crash: stack overflow
// #output: stack trace:
// #output: stack_overflow_deeper  tests/cases/run/stack_overflow.bsl:8
fn deeper(n: u64) u64 {
    var pad: [64]u64 = undefined;
    pad[0] = deeper(n + 1);
    return pad[0] + n;
}

pub fn main() void {
    _ = deeper(0);
}
