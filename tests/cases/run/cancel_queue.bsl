// 取消一组协程：等队列的也醒——get 给 null（while (q.get(fs)) |x| 自己停）、put 给 error.canceled；队列里有的照样先取到；
// Group.deinit 取消、等它们退出，不会死等（2026-12-29：聊天服务里写协程等着队列，取消不醒，连接退不掉）。
// 事件版、模拟的各跑一遍；等锁的不响应取消
// #not: wasm32（wasm32-wasip1 没有线程）
// #test
// #output: ok   事件版
// #output: ok   模拟的
// #output: 2 passed, 0 failed
import std.io;
import std.core.mem;
import std.core.testing;

const Seen = struct { got: u32 = 0, stopped: u32 = 0, refused: bool = false };

fn taker(fs: io.Io, q: *io.Queue(u32), s: *Seen) void {
    while (q.get(fs)) |x| s.got += x;
    s.stopped += 1;
}

fn putter(fs: io.Io, q: *io.Queue(u32), s: *Seen) void {
    for i in [0 as u32 .. 100) {
        q.put(fs, i) catch |e| { s.refused = e == error.canceled; return; };
    }
}

fn all(fs: io.Io, a: mem.Allocator) !void {
    var s = Seen{};
    var empty = io.Queue(u32).init(a, 4);
    defer empty.deinit(a);
    var full = io.Queue(u32).init(a, 2);
    defer full.deinit(a);
    var g = io.Group.init(fs, a);
    defer g.deinit();
    for _ in [0..3) { try g.spawn(taker, .{ fs, &empty, &s }); }
    try g.spawn(putter, .{ fs, &full, &s });
    try fs.sleep(.from_ms(2)); // 都等上了
    try empty.put(fs, 7);
    try fs.sleep(.from_ms(2));
    g.deinit();
    try #expect(s.got == 7 and s.stopped == 3 and s.refused);
    // 已经取消的组里起来的：手上有的取完，要等的时候才停
    try empty.put(fs, 1);
    try empty.put(fs, 2);
    var h = io.Group.init(fs, a);
    defer h.deinit(); // wait 过的再 deinit 什么也不做
    h.cancel();
    try h.spawn(taker, .{ fs, &empty, &s });
    h.wait();
    try #expect(s.got == 10 and s.stopped == 4);
}

test "事件版" {
    var ev = try io.Evented.init(testing.allocator(), .{});
    defer ev.deinit();
    try ev.run(all, .{ ev.io(), testing.allocator() });
}

test "模拟的" {
    var sim = io.SimIo.init(testing.allocator(), .{ .seed = 3 });
    defer sim.deinit();
    try sim.run(all, .{ sim.io(), testing.allocator() });
}
