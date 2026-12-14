// debug 档的锁持有者检查（std.core.sync）：自己锁自己会死锁，panic 说清楚；release 档没有这个检查（看 lock_size 那个用例）
// #exit: 101
// #output: panic: Mutex.lock: this thread already holds it
import std.thread.sync;

pub fn main() void {
    var m: sync.Mutex = .{};
    var g = m.lock();
    defer g.deinit();
    var again = m.lock(); // 同一个线程再拿：panic，不是永远等下去
    defer again.deinit();
}
