// io.Group 里会出错的函数：join 交出头一个错误（带着来路和说的是什么），别的跟着取消；自己取消的不算出错；阻塞版也一样
// #not: wasm32（没有线程）
// #output: blocking: not_found about 'gone.txt'
// #output: evented: not_found about 'gone.txt', the slow ones stopped early true
// #output: all fine: 6
// #output: canceled by hand: ok
import std.core.atomic.{Atomic};
import std.core.time.{Duration, Instant};
import std.core.mem;
import std.diag;
import std.heap;
import std.io;

fn load(fs: io.Io, path: []const u8) !void {
    const data = try io.read_file(fs, heap.gpa(), path);
    mem.free(heap.gpa(), data);
}

fn slow(fs: io.Io, d: Duration) !void { try fs.sleep(d); }

fn add(n: *Atomic(u32), by: u32) !void { _ = n.fetch_add(by, .relaxed); }

fn first_error(fs: io.Io, long: Duration) !void {
    var g = io.Group.init(fs, heap.gpa());
    defer g.deinit();
    for _ in [0 as u32..3) { try g.spawn(slow, .{ fs, long }); }
    try g.spawn(load, .{ fs, "gone.txt" });
    try g.join();
}

fn evented(fs: io.Io) !void {
    var buf: [200]u8 = undefined;
    const t = Instant.now();
    if (first_error(fs, .from_secs(30))) |_| {} else |e| {
        const said = diag.error_said(&buf);
        io.println($"evented: {e} about '{said}', the slow ones stopped early {t.elapsed() < Duration.from_secs(5)}");
    }
    var n = Atomic(u32).init(0);
    var g = io.Group.init(fs, heap.gpa());
    defer g.deinit();
    for i in [1 as u32..4) { try g.spawn(add, .{ &n, i }); }
    try g.join();
    io.println($"all fine: {n.load(.relaxed)}");

    var h = io.Group.init(fs, heap.gpa());
    defer h.deinit();
    try h.spawn(slow, .{ fs, Duration.from_secs(30) });
    h.cancel();
    if (h.join()) |_| io.println("canceled by hand: ok") else |e| io.println($"canceled by hand: {e}");
}

pub fn main() !void {
    var buf: [200]u8 = undefined;
    if (first_error(io.blocking(), .from_ms(1))) |_| {} else |e| io.println($"blocking: {e} about '{diag.error_said(&buf)}'");
    var ev = try io.Evented.init(heap.gpa(), .{});
    defer ev.deinit();
    try ev.run(evented, .{ev.io()});
}
