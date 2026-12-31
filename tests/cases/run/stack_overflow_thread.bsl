// 别的线程里栈溢出：崩溃处理在那个线程的备用栈上报出是什么和调用栈，退出码 102（std 起的线程都装了备用栈）。
// 只断言一定出现的递归调用那行
// #not: loongarch64（同 run/stack_overflow：qemu-user 里经信号帧展开不了）
// #exit: 102
// #output: crash: stack overflow
// #output: stack trace:
// #output: stack_overflow_thread.deeper
// #output: stack_overflow_thread.bsl:14
import std.heap;
import std.thread;

@allow(.recursion) fn deeper(n: u64) u64 {
    var pad: [64]u64 = undefined;
    pad[0] = deeper(n + 1);
    return pad[0] + n;
}

fn work() void {
    _ = deeper(0);
}

pub fn main() void {
    var t = thread.spawn(heap.gpa(), .{ .name = "deep" }, work) catch return;
    t.join();
}
// #not: wasm32（wasm32-wasip1 没有线程；放在最后：上面的行号不变，输出里要对行号）
