// 没登记的线程读 Snapshot：debug 档 panic（它拿到的指针随时可能被放掉）
// #exit: 101
// #output: panic: Snapshot.load: this thread isn't registered (call sync.register_reader() first)
import std.core.mem;
import std.thread.sync;

var snap: sync.Snapshot(u32) = .{};

pub fn main() anyerror!void {
    snap.publish(mem.c_allocator(), 7) catch |err| return err;
    _ = snap.load();
}
