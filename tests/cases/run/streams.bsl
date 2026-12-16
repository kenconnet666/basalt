// 异步序列（co.Stream(T)，syntax.md 第 19.1 节）：async fn 里既 await 又 yield；for await 在任务 / 流里接（yield 时对称转移回来）；
// break 提前结束时流的帧放掉、它的 关闭回调 照跑；流里 for await 别的流；不在 async fn 里用 next() / for 一个个拿
// #output: sum: 1 11 21 [done] = 33
// #output: break: 1 11 21 [done] = 33
// #output: nested: 2 22 [done] = 24
// #output: sync: 1 11 [done] | for 1 11 21 31 [done]
import std.io;
import std.core.co;

async fn value(x: u32) co.Task(u32) {
    return x * 10;
}

async fn numbers(n: u32) co.Stream(u32) {
    #coro_on_close(|| => { io.print(" [done]"); });
    for (0..n) |i| {
        const v = await value(i as u32);
        yield v + 1;
    }
}

async fn sum(n: u32) co.Task(u32) {
    var total: u32 = 0;
    for await (numbers(n)) |x| {
        io.print($" {x}");
        total += x;
    }
    return total;
}

async fn until_big() co.Task(u32) {
    var total: u32 = 0;
    for await (numbers(100)) |x| {
        io.print($" {x}");
        total += x;
        if (x > 20) break;
    }
    return total;
}

// 流里接别的流
async fn doubled(n: u32) co.Stream(u32) {
    for await (numbers(n)) |x| yield x * 2;
}

async fn sum_doubled(n: u32) co.Task(u32) {
    var total: u32 = 0;
    for await (doubled(n)) |x| {
        io.print($" {x}");
        total += x;
    }
    return total;
}

pub fn main() void {
    io.print("sum:");
    var a = sum(3);
    const ra = a.run();
    io.print($" = {ra}\n");
    io.print("break:");
    var b = until_big();
    const rb = b.run();
    io.print($" = {rb}\n");
    io.print("nested:");
    var c = sum_doubled(2);
    const rc = c.run();
    io.print($" = {rc}\n");
    io.print("sync:");
    var s = numbers(2);
    while (s.next()) |x| io.print($" {x}");
    s.deinit();
    io.print(" | for");
    for (numbers(4)) |x| io.print($" {x}");
    io.print("\n");
}
