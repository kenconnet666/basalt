// 有栈协程里栈溢出：崩溃处理照样报出是什么和调用栈，退出码 102。Windows 上协程的栈按需提交，软保护区挪到底时内核报栈溢出，
// 留给处理的是协程自己的保证量（std.sys.pages）；只断言一定出现的递归调用那行
// #not: loongarch64（同 run/stack_overflow：qemu-user 里经信号帧展开不了）
// #exit: 102
// #output: crash: stack overflow
// #output: stack trace:
// #output: co_stack_overflow.deeper
// #output: co_stack_overflow.bsl:13
import std.core.co;

@allow(.recursion) fn deeper(n: u64) u64 {
    var pad: [64]u64 = undefined;
    pad[0] = deeper(n + 1);
    return pad[0] + n;
}

fn work() void {
    _ = deeper(0);
}

pub fn main() void {
    var c = co.spawn(.{}, work) catch return;
    c.resume();
    c.deinit();
}
// #not: wasm32（wasm 不能切栈（有栈协程；放在最后：上面的行号不变，输出里要对行号）；放在最后：上面的行号不变，输出里要对行号）
