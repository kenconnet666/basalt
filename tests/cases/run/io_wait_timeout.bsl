// #test
// #not: wasm32（wasm32-wasip1 没有线程）
// 协程用的事件、队列、条件变量最多等多久：阻塞版、事件版、模拟的都一样；提前叫醒的计时器作废、取消的不等到点
import std.core.mem;
import std.core.time.{Duration, Instant};
import std.core.testing;
import std.io;

const Shared = struct {
    a: mem.Allocator, rang: io.Event = .{}, never: io.Event = .{}, q: io.Queue(u32), canceled: bool = false
};

fn ring(fs: io.Io, s: *Shared, after: u64) !void {
    try fs.sleep(.from_ms(after));
    s.rang.set(fs);
    try s.q.put(fs, 7);
}

fn stuck(fs: io.Io, s: *Shared) void {
    _ = s.never.wait_timeout(fs, .from_secs(3600)) catch |e| { s.canceled = e == error.canceled; return; };
}

// 取消一组在等的，数有几个是 error.canceled 出来的：组等得到它们，条件变量的锁也都放了
const Waits = struct { m: io.Mutex = .{}, c: io.Condition = .{}, e: io.Event = .{}, s: io.Semaphore = .{}, b: io.Barrier = .{ .count = 2 }, out: u32 = 0 };

fn waits(fs: io.Io, w: *Waits, how: u32) !void {
    defer w.out += 1;
    switch (how) {
        0 => try w.e.wait(fs),
        1 => {
            var held = w.m.lock(fs);
            defer held.deinit();
            while (true) try w.c.wait(&held);
        },
        2 => {
            var held = w.m.lock(fs);
            defer held.deinit();
            while (!try w.c.wait_timeout(&held, .from_secs(3600))) {}
        },
        3 => try w.s.acquire(fs),
        else => _ = try w.b.wait(fs),
    }
    w.out += 100; // 不该走到
}

fn nobody_signals(fs: io.Io) !bool {
    var m: io.Mutex = .{};
    var c: io.Condition = .{};
    var held = m.lock(fs);
    defer held.deinit();
    return c.wait_timeout(&held, .from_ms(5));
}

fn body(fs: io.Io, a: mem.Allocator, cancels: bool) !void {
    var s = Shared{ .a, .q = .init(a, 4) };
    defer s.q.deinit(a);
    try #expect(!try s.rang.wait_timeout(fs, .from_ms(5)));
    try #expect_error(error.timed_out, s.q.get_timeout(fs, .from_ms(5)));
    var g = io.Group.init(fs, a);
    defer g.deinit();
    const began = Instant.now();
    try g.spawn(ring, .{ fs, &s, 20 });
    try #expect(try s.rang.wait_timeout(fs, .from_secs(3600)));
    try #expect((try s.q.get_timeout(fs, .from_secs(3600))) == 7);
    try #expect(began.elapsed().ns < Duration.from_secs(60).ns);
    try g.join();
    // 条件变量：没人叫，到点醒，锁还在手里
    try #expect(!try nobody_signals(fs));
    s.q.close(fs);
    try #expect((try s.q.get_timeout(fs, .from_secs(3600))) == null);
    if (!cancels) return; // 阻塞版的线程打不断
    try g.spawn(stuck, .{ fs, &s });
    try fs.sleep(.from_ms(5));
    g.cancel();
    g.wait();
    try #expect(s.canceled and began.elapsed().ns < Duration.from_secs(60).ns);
    var w = Waits{};
    var all = io.Group.init(fs, a);
    defer all.deinit();
    for how in [0 as u32..5) { try all.spawn(waits, .{ fs, &w, how }); }
    try fs.sleep(.from_ms(5));
    all.cancel();
    all.wait();
    try #expect(w.out == 5);
}

test "阻塞版" {
    try body(io.blocking(), testing.allocator(), false);
}

test "事件版" {
    try io.run(|fs| => body(fs, testing.allocator(), true));
}

test "模拟的：一小时的时限也马上跑完" {
    var sim = io.SimIo.init(testing.allocator(), .{ .seed = 1 });
    defer sim.deinit();
    try sim.run(body, .{ sim.io(), testing.allocator(), true });
}
