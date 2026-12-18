// debug 档的锁持有者检查：别的线程去放主线程拿着的锁，panic
// #not: wasm32（wasm32-wasip1 没有线程）
// #exit: 101
// #output: panic: Mutex.unlock: this thread doesn't hold it
import std.core.mem;
import std.thread.sync;
import std.thread;

fn steal(m: *sync.Mutex) void {
    m.unlock();
}

pub fn main() void {
    var m: sync.Mutex = .{};
    m.lock_raw();
    var t = thread.spawn(mem.c_allocator(), .{}, steal, .{&m}) catch return;
    t.join();
}
