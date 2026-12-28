// 协程拿着线程锁去等：下一个要这把锁的协程会把整个循环卡住，可是平时撞不上——debug 档第一次让出就说。
// 进循环以前就拿着的、等以前放掉的、io 的锁都不管
// #not: wasm32（wasm32-wasip1 没有线程）
// #exit: 101
// #output: fine 3
// #output: panic: this coroutine waits (for IO, or to let others run) while it holds a lock of std.thread.sync
import std.core.mem;
import std.core.time;
import std.io;
import std.thread.sync;

var outside: sync.Mutex = .{};
var table: sync.RwLock = .{};
var shared: io.RwLock = .{};
var n: i32 = 0;

fn good(fs: io.Io) !void {
    var g = table.write();
    n += 1;
    g.deinit();
    var h = shared.write(fs);
    defer h.deinit();
    try fs.sleep(time.Duration.from_ms(1));
    n += 2;
}

fn bad(fs: io.Io) !void {
    var g = table.read();
    defer g.deinit();
    try fs.sleep(time.Duration.from_ms(1));
}

pub fn main() !void {
    var ev = try io.Evented.init(mem.c_allocator(), .{});
    defer ev.deinit();
    var g = outside.lock();
    defer g.deinit();
    try ev.run(good, .{ev.io()});
    io.println($"fine {n}");
    try ev.run(bad, .{ev.io()});
}
