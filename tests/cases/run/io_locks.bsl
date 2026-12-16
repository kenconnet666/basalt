// 协程用的锁和队列（std.md 第 3.3 节，std/core/io/locks.bsl）：Mutex 保护跨让出点的读改写、Semaphore 限制同时几个、Event 放行、
// RwLock 不让读者读到写了一半的、Condition 的 broadcast、Barrier 每轮放行、
// Queue 有界的生产者 / 消费者和 close；同样的代码在阻塞版（线程）和事件版（协程）上跑
// #test
// #output: ok   阻塞版
// #output: ok   事件版
// #output: ok   别的线程叫醒循环里的协程
// #output: 3 passed, 0 failed
import std.io;
import std.core.mem;
import std.thread;
import std.core.testing;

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
        var g = s.m.lock(fs);
        const v = s.count;
        fs.sleep(.from_ns(1000)) catch {};
        s.count = v + 1;
        g.deinit();
    }
}

fn limited(fs: io.Io, s: *Shared) void {
    s.sem.acquire(fs);
    {
        var g = s.m.lock(fs);
        s.inside += 1;
        if (s.inside > s.most) s.most = s.inside;
        g.deinit();
    }
    fs.sleep(.from_ms(2)) catch {};
    {
        var g = s.m.lock(fs);
        s.inside -= 1;
        g.deinit();
    }
    s.sem.release(fs, 1);
}

fn waiter(fs: io.Io, s: *Shared) void {
    s.go.wait(fs);
    var g = s.m.lock(fs);
    s.released += 1;
    g.deinit();
}

const Board = struct {
    rw: io.RwLock = .{},
    a: u32 = 0,
    b: u32 = 0, // 写的时候两个一起改：读到的总是相等
    torn: bool = false,
    m: io.Mutex = .{},
    cond: io.Condition = .{},
    ready: bool = false,
    woke: u32 = 0,
    bar: io.Barrier = .{ .count = 4 },
    last: u32 = 0, // 屏障里拿到 0（最后到）的个数
};

fn rw_writer(fs: io.Io, s: *Board) void {
    for (0..20) |_| {
        var g = s.rw.write(fs);
        s.a += 1;
        fs.sleep(.from_ns(1000)) catch {};
        s.b += 1;
        g.deinit();
    }
}

fn rw_reader(fs: io.Io, s: *Board) void {
    for (0..20) |_| {
        var g = s.rw.read(fs);
        const x = s.a;
        fs.sleep(.from_ns(1000)) catch {};
        if (s.b != x) s.torn = true;
        g.deinit();
    }
}

fn cond_waiter(fs: io.Io, s: *Board) void {
    var g = s.m.lock(fs);
    while (!s.ready) s.cond.wait(&g);
    s.woke += 1;
    g.deinit();
}

fn at_barrier(fs: io.Io, s: *Board) void {
    for (0..3) |_| { // 三轮
        if (s.bar.wait(fs) == 0) {
            var g = s.m.lock(fs);
            s.last += 1;
            g.deinit();
        }
    }
}

fn producer(fs: io.Io, q: *io.Queue(u32), from: u32) void {
    for (0..100) |i| q.put(fs, from + (i as u32)) catch return;
}

fn consumer(fs: io.Io, q: *io.Queue(u32), sum: *u64, m: *io.Mutex) void {
    while (q.get(fs)) |v| {
        var g = m.lock(fs);
        sum.* += v;
        g.deinit();
    }
}

fn exercise(fs: io.Io, a: mem.Allocator) anyerror!void {
    var s: Shared = .{};
    {
        var g = io.Group.init(fs, a);
        for (0..5) |_| (g.spawn(bump, .{ fs, &s }) catch |err| return err);
        g.wait();
    }
    #expect(s.count == 100) catch |err| return err;

    {
        var g = io.Group.init(fs, a);
        for (0..10) |_| (g.spawn(limited, .{ fs, &s }) catch |err| return err);
        g.wait();
    }
    #expect(s.most >= 1 and s.most <= 3) catch |err| return err;

    {
        var g = io.Group.init(fs, a);
        for (0..4) |_| (g.spawn(waiter, .{ fs, &s }) catch |err| return err);
        fs.sleep(.from_ms(5)) catch {};
        #expect(s.released == 0) catch |err| return err;
        s.go.set(fs);
        g.wait();
    }
    #expect(s.released == 4) catch |err| return err;

    // 读写锁：写的中间让出也没有读者读到一半；条件变量的 broadcast；屏障三轮、每轮一个拿到 0
    var bd: Board = .{};
    {
        var g = io.Group.init(fs, a);
        for (0..2) |_| (g.spawn(rw_writer, .{ fs, &bd }) catch |err| return err);
        for (0..3) |_| (g.spawn(rw_reader, .{ fs, &bd }) catch |err| return err);
        g.wait();
    }
    #expect(!bd.torn and bd.a == 40 and bd.b == 40) catch |err| return err;
    {
        var g = io.Group.init(fs, a);
        for (0..3) |_| (g.spawn(cond_waiter, .{ fs, &bd }) catch |err| return err);
        fs.sleep(.from_ms(5)) catch {};
        {
            var mg = bd.m.lock(fs);
            bd.ready = true;
            mg.deinit();
        }
        bd.cond.broadcast(fs);
        g.wait();
    }
    #expect(bd.woke == 3) catch |err| return err;
    {
        var g = io.Group.init(fs, a);
        for (0..4) |_| (g.spawn(at_barrier, .{ fs, &bd }) catch |err| return err);
        g.wait();
    }
    #expect(bd.last == 3) catch |err| return err;

    // 容量 4 的队列：3 个生产者各放 100 个，2 个消费者取到关上
    var q = io.Queue(u32).init(a, 4) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        var sum: u64 = 0;
        var sm: io.Mutex = .{};
        var consumers = io.Group.init(fs, a);
        for (0..2) |_| (consumers.spawn(consumer, .{ fs, &q, &sum, &sm }) catch |err| break :finish err);
        var producers = io.Group.init(fs, a);
        for (0..3) |k| (producers.spawn(producer, .{ fs, &q, (k as u32) * 1000 }) catch |err| break :finish err);
        producers.wait();
        q.close(fs);
        consumers.wait();
        // 0..99 + 1000..1099 + 2000..2099
        #expect(sum == 3 * 4950 + 100 * 1000 + 100 * 2000) catch |err| break :finish err;
        #expect_error(error.closed, q.put(fs, 1)) catch |err| break :finish err;
        #expect(q.get(fs) == null and !q.try_put(fs, 1)) catch |err| break :finish err;
        break :finish null;
    };
    q.deinit(a);
    if (failed_with) |failure| return failure;
}

test "阻塞版" {
    exercise(io.blocking(), testing.allocator()) catch |err| return err;
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a) catch {
        failed.* = true;
    };
}

// 一个普通的线程往队列里放（它的 futex_wake 请循环的线程去叫），循环里的协程取
fn thread_producer(fs: io.Io, q: *io.Queue(u32)) void {
    thread.sleep(.from_ms(20));
    for (0..50) |i| q.put(fs, i as u32) catch return;
    q.close(fs);
}

fn from_thread_main(ev: *io.Evented, a: mem.Allocator, sum: *u32) void {
    const fs = ev.io();
    var q = io.Queue(u32).init(a, 4) catch return;
    var t = thread.spawn(a, .{}, thread_producer, .{ fs, &q }) catch { q.deinit(a); return; };
    while (q.get(fs)) |v| sum.* += v;
    t.join();
    q.deinit(a);
}

test "别的线程叫醒循环里的协程" {
    const a = testing.allocator();
    var ev = io.Evented.init(a, .{ .wake_from_threads = true }) catch |err| return err;
    var sum: u32 = 0;
    ev.run(from_thread_main, .{ &ev, a, &sum });
    #expect(sum == 1225) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}

test "事件版" {
    const a = testing.allocator();
    var ev = io.Evented.init(a, .{}) catch |err| return err;
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    #expect(!failed) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}
