// 锁顺序检查（--sanitize=thread，只在 Linux）：std.core.sync 的锁带 ThreadSanitizer 的注解，一个线程先拿 a 再拿 b、
// 另一个先拿 b 再拿 a（先后跑完，不会真的死锁），TSan 也报 lock-order-inversion（潜在的死锁），退出码 66
// #sanitize: thread
// #exit: 66
// #output: ThreadSanitizer: lock-order-inversion (potential deadlock)
import std.thread;
import std.core.mem;
import std.thread.sync;

var a: sync.Mutex = .{};
var b: sync.Mutex = .{};
var n: u32 = 0;

fn a_then_b() void {
    var ga = a.lock();
    defer ga.deinit();
    var gb = b.lock();
    defer gb.deinit();
    n += 1;
}

fn b_then_a() void {
    var gb = b.lock();
    defer gb.deinit();
    var ga = a.lock();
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
