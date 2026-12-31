// 真崩溃（std.md 第 0.1 节）：栈溢出时崩溃处理打出是什么和调用栈（落在 .bsl 的行上），退出码 102。
// 碰到保护页的是哪条指令随栈的布局变（函数入口或者写 pad），只断言一定出现的递归调用那行
// #not: loongarch64（qemu-user 里经信号帧展开不了）
// #exit: 102
// #output: crash: stack overflow
// #output: stack trace:
// #output: stack_overflow.deeper
// #output: stack_overflow.bsl:11
@allow(.recursion) fn deeper(n: u64) u64 {
    var pad: [64]u64 = undefined;
    pad[0] = deeper(n + 1);
    return pad[0] + n;
}

pub fn main() void {
    _ = deeper(0);
}
// #not: wasm32（wasm 上没有调用栈、栈的保护页；放在最后：上面的行号不变，输出里要对行号）
