// 协程里的 defer：生成器中途放掉（销毁）时做，任务做完时做
// #output: got 0
// #output: got 1
// #output: gen cleanup
// #output: task task cleanup
// #output: 5
import std.core.co;
import std.io;

async fn count() co.Gen(u32) {
    defer io.println("gen cleanup");
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        yield i;
    }
}

async fn work() co.Task(u32) {
    defer io.println("task cleanup");
    return 5;
}

pub fn main() void {
    var g = count();
    for x in g {
        io.println($"got {x}");
        if (x == 1) break;
    }
    g.deinit();
    var t = work();
    io.println($"task {t.run()}");
    t.deinit();
}
