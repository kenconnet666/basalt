// 任务里 panic：除了本线程的调用栈（只有 leaf 和 run），还打出异步的调用栈——沿“谁在 await 我”往上：leaf ← middle ← outer
// （运行时的 bs_coro_current + 帧头里等待者的偏移，codegen/coro.bsl；两个平台打出来一样）
// #exit: 101
// #output: panic: boom in leaf
// #output: async stack (the tasks awaiting this one):
// #output: #0 async_stack.leaf
// #output: #1 async_stack.middle
// #output: #2 async_stack.outer
import std.core.co;
import std.io;

async fn leaf(n: u32) co.Task(u32) {
    if (n > 2) #panic("boom in leaf");
    return n;
}

async fn middle(n: u32) co.Task(u32) {
    const a = await leaf(1);
    const b = await leaf(n);
    return a + b;
}

async fn outer(n: u32) co.Task(u32) {
    return await middle(n);
}

pub fn main() void {
    var t = outer(5);
    io.println($"{t.run()}");
}
