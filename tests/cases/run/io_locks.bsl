// 协程用的锁和队列（std.md 第 3.3 节，std/io/locks.bsl）：Mutex 保护跨让出点的读改写、Semaphore 限制同时几个、Event 放行、
// Queue 有界的生产者 / 消费者和 close；同样的代码在阻塞版（线程）和事件版（协程）上跑
// #test
// #output: ok   阻塞版
// #output: ok   事件版
// #output: 2 passed, 0 failed
import std.io;
import std.mem;
import std.testing;

const Shared = struct {
    m: io.Mutex = .{},
    count: u32 = 0,
    sem: io.Semaphore = .{ .permits = 3 },
    inside: u32 = 0, // 同时在信号量里的个数
    most: u32 = 0,
    go: io.Event = .{},
    released: u32 = 0,
};

// 拿着锁时让出一下：没有锁的话别的协程会在中间插进来，加丢
fn bump(fs: io.Io, s: *Shared) void {
    for (0..20) |_| {
        scope g = s.m.lock(fs);
        const v = s.count;
        fs.sleep(.from_ns(1000)) catch {};
        s.count = v + 1;
    }
}

fn limited(fs: io.Io, s: *Shared) void {
    s.sem.acquire(fs);
    {
        scope g = s.m.lock(fs);
        s.inside += 1;
        if (s.inside > s.most) s.most = s.inside;
    }
    fs.sleep(.from_ms(2)) catch {};
    {
        scope g = s.m.lock(fs);
        s.inside -= 1;
    }
    s.sem.release(fs, 1);
}

fn waiter(fs: io.Io, s: *Shared) void {
    s.go.wait(fs);
    scope g = s.m.lock(fs);
    s.released += 1;
}

fn producer(fs: io.Io, q: *io.Queue(u32), from: u32) void {
    for (0..100) |i| q.put(fs, from + (i as u32)) catch return;
}

fn consumer(fs: io.Io, q: *io.Queue(u32), sum: *u64, m: *io.Mutex) void {
    while (q.get(fs)) |v| {
        scope g = m.lock(fs);
        sum.* += v;
    }
}

fn exercise(fs: io.Io, a: mem.Allocator) !void {
    var s: Shared = .{};
    {
        var g = io.Group.init(fs, a);
        for (0..5) |_| try g.spawn(bump, .{ fs, &s });
        g.wait();
    }
    try #expect(s.count == 100);

    {
        var g = io.Group.init(fs, a);
        for (0..10) |_| try g.spawn(limited, .{ fs, &s });
        g.wait();
    }
    try #expect(s.most >= 1 and s.most <= 3);

    {
        var g = io.Group.init(fs, a);
        for (0..4) |_| try g.spawn(waiter, .{ fs, &s });
        fs.sleep(.from_ms(5)) catch {};
        try #expect(s.released == 0);
        s.go.set(fs);
        g.wait();
    }
    try #expect(s.released == 4);

    // 容量 4 的队列：3 个生产者各放 100 个，2 个消费者取到关上
    var q = try io.Queue(u32).init(a, 4);
    defer q.deinit(a);
    var sum: u64 = 0;
    var sm: io.Mutex = .{};
    var consumers = io.Group.init(fs, a);
    for (0..2) |_| try consumers.spawn(consumer, .{ fs, &q, &sum, &sm });
    var producers = io.Group.init(fs, a);
    for (0..3) |k| try producers.spawn(producer, .{ fs, &q, (k as u32) * 1000 });
    producers.wait();
    q.close(fs);
    consumers.wait();
    // 0..99 + 1000..1099 + 2000..2099
    try #expect(sum == 3 * 4950 + 100 * 1000 + 100 * 2000);
    try #expect_error(error.closed, q.put(fs, 1));
    try #expect(q.get(fs) == null and !q.try_put(fs, 1));
}

test "阻塞版" {
    try exercise(io.blocking(), testing.allocator());
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a) catch {
        failed.* = true;
    };
}

test "事件版" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    try #expect(!failed);
}
