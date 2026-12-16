// sync.Snapshot(T)（std.md 第 2.2.2 节，RCU 的 QSBR）：读者登记、load 不加锁、每轮报一次静止点；写者整份换。
// 读到的总是完整的一份（a + b == 0、数据和 a 对得上）；读者都走了以后旧版本全放掉
// #output: snapshot torn 0 published 2000 last 2000 pending 0
// #release
import std.io;
import std.core.mem;
import std.thread.sync;
import std.thread;

const Table = struct {
    a: i64,
    b: i64,
    data: [64]u8,
};

var snap: sync.Snapshot(Table) = .{};
var stop: u32 = 0;
var torn: u32 = 0;
var last: i64 = 0;

fn reader() void {
    sync.register_reader();
    while (#atomic_load(&stop, .acquire) == 0) {
        if (snap.load()) |t| {
            var ok = t.a + t.b == 0;
            for d in t.data {
                if (d != (t.a & 0xFF) as u8) ok = false;
            }
            if (!ok) _ = #atomic_rmw(&torn, .add, 1, .relaxed);
        }
        sync.quiescent(); // 这一轮拿到的指针不再用
    }
    sync.unregister_reader();
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var ts: [3]thread.Thread(void) = undefined;
    for *t in &ts { t.* = thread.spawn(a, .{}, reader, .{}) catch |err| return err; }
    for i in [1..2001) {
        var t = Table{ .a = i as i64, .b = -(i as i64), .data = undefined };
        for *d in &t.data { d.* = (i & 0xFF) as u8; }
        snap.publish(a, t) catch |err| return err;
    }
    #atomic_store(&stop, 1, .release);
    for *t in &ts { t.join(); }
    snap.collect(); // 读者都注销了：旧版本都能放
    sync.register_reader();
    last = snap.load().?.a;
    sync.unregister_reader();
    io.println($"snapshot torn {torn} published 2000 last {last} pending {snap.pending_count()}");
    snap.deinit();
}
