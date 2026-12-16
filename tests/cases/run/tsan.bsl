// ThreadSanitizer（--sanitize=thread，第八批，只在 Linux）：两个线程不加锁地改同一个全局变量，TSan 报 data race（指到 .bsl 的行），
// 进程照常跑完、退出码 66（TSan 的默认）
// #sanitize: thread
// #exit: 66
// #output: ThreadSanitizer: data race
// #output: tsan.bsl:13
import std.thread;
import std.core.mem;

var counter: u32 = 0;

fn bump() void {
    for _ in [0..1000) { counter += 1; }
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var t1 = thread.spawn(a, .{}, bump, .{}) catch |err| return err;
    var t2 = thread.spawn(a, .{}, bump, .{}) catch |err| return err;
    t1.join();
    t2.join();
}
