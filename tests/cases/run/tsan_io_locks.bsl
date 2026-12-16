// io 的协程锁也带 ThreadSanitizer 的注解（std.core.diag.lockhooks；--sanitize=thread，只在 Linux）：阻塞版的 Io 下它们就是线程锁，
// 一个线程先拿 a 再拿 b、另一个先拿 b 再拿 a（先后跑完，不会真的死锁），TSan 认得是锁、报 lock-order-inversion，退出码 66
// #sanitize: thread
// #exit: 66
// #output: ThreadSanitizer: lock-order-inversion (potential deadlock)
import std.thread;
import std.core.mem;
import std.io;

var a: io.Mutex = .{};
var b: io.Mutex = .{};
var n: u32 = 0;

fn a_then_b() void {
    const fs = io.blocking();
    var ga = a.lock(fs);
    defer ga.deinit();
    var gb = b.lock(fs);
    defer gb.deinit();
    n += 1;
}

fn b_then_a() void {
    const fs = io.blocking();
    var gb = b.lock(fs);
    defer gb.deinit();
    var ga = a.lock(fs);
    defer ga.deinit();
    n += 1;
}

pub fn main() anyerror!void {
    const al = mem.c_allocator();
    var t1 = thread.spawn(al, .{}, a_then_b, .{}) catch |err| return err;
    t1.join();
    var t2 = thread.spawn(al, .{}, b_then_a, .{}) catch |err| return err;
    t2.join();
}
