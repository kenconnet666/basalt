// 线程、原子、锁（std.md 第 2 节）：spawn 收“函数 + 参数元组”、join 拿返回值、deinit 时 join、detach；
// Atomic(T)、Mutex / Locked(T) / RwLock / Condition / Semaphore / WaitGroup / Event / Once / Barrier / Latch / SpinLock 在几个线程里一起用
// #output: atomic 40000 sum 199980000
// #output: mutex 40000 locked 40000 spin 40000
// #output: rw 8000 readers ok
// #output: cond 10 sem max<=2 true
// #output: wg 8 once 1 barrier 3 latch ok event ok
// #output: timeout true true
import std.io;
import std.core.mem;
import std.thread;
import std.core.atomic;
import std.thread.sync;
import std.core.time;

const Shared = struct {
    hits: atomic.Atomic(u64) = .{},
    m: sync.Mutex = .{},
    plain: u64 = 0,
    stats: sync.Locked(u64) = .{ .value = 0 },
    spin: sync.SpinLock = .{},
    spun: u64 = 0,
    rw: sync.RwLocked(u64) = .{ .value = 0 },
    bad_reads: atomic.Atomic(u32) = .{},
};

fn count(s: *Shared, n: u64) u64 {
    var sum: u64 = 0;
    for (0..n) |i| {
        _ = s.hits.fetch_add(1, .relaxed);
        sum += i;
        {
            var g = s.m.lock();
            s.plain += 1;
            g.deinit();
        }
        {
            var g = s.stats.lock();
            g.value.* += 1;
            g.deinit();
        }
        {
            var g = s.spin.lock();
            s.spun += 1;
            g.deinit();
        }
    }
    return sum;
}

fn rw_work(s: *Shared, n: u32) void {
    for (0..n) |i| {
        if (i % 4 == 0) {
            var w = s.rw.write();
            w.value.* += 1;
            w.value.* += 1; // 写的时候没人读：读到的永远是偶数
            w.deinit();
        } else {
            var r = s.rw.read();
            if (r.value.* % 2 != 0) _ = s.bad_reads.fetch_add(1, .relaxed);
            r.deinit();
        }
    }
}

const Queue = struct {
    m: sync.Mutex = .{},
    c: sync.Condition = .{},
    items: u32 = 0,
    taken: u32 = 0,
};

fn producer(q: *Queue) void {
    for (0..10) |_| {
        var g = q.m.lock();
        q.items += 1;
        q.c.signal();
        g.deinit();
    }
}

fn consumer(q: *Queue) void {
    var g = q.m.lock();
    while (q.taken < 10) {
        while (q.items == 0) q.c.wait(&g);
        q.items -= 1;
        q.taken += 1;
    }
    g.deinit();
}

const Gate = struct {
    sem: sync.Semaphore = .{ .count = 2 },
    inside: atomic.Atomic(u32) = .{},
    max: atomic.Atomic(u32) = .{},
    wg: sync.WaitGroup = .{},
    once: sync.Once = .{},
    inits: atomic.Atomic(u32) = .{},
    barrier: sync.Barrier = .{ .parties = 3 },
    rounds: atomic.Atomic(u32) = .{},
    latch: sync.Latch = .{ .count = 3 },
};

var gate_for_once: ?*Gate = null;

fn init_once() void {
    _ = gate_for_once.?.inits.fetch_add(1, .relaxed);
}

fn gated(g: *Gate) void {
    g.sem.acquire();
    const now = g.inside.fetch_add(1, .acq_rel) + 1;
    _ = g.max.fetch_max(now, .relaxed);
    thread.sleep(time.Duration.from_ms(2));
    _ = g.inside.fetch_sub(1, .acq_rel);
    g.sem.release(1);
    g.once.call(init_once);
    g.wg.done();
}

fn at_barrier(g: *Gate) void {
    for (0..3) |_| _ = g.barrier.wait();
    _ = g.rounds.fetch_add(1, .relaxed);
    g.latch.count_down();
}

fn set_later(e: *sync.Event) void {
    thread.sleep(time.Duration.from_ms(5));
    e.set();
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var s = Shared{};
    var ts: [4]thread.Thread(u64) = undefined;
    for (0..4) |i| ts[i] = thread.spawn(a, .{ .name = "count" }, count, .{ &s, 10000 as u64 }) catch |err| return err;
    var sum: u64 = 0;
    for (&ts) |*t| sum += t.join();
    io.println($"atomic {s.hits.load(.seq_cst)} sum {sum}");
    io.println($"mutex {s.plain} locked {s.stats.value} spin {s.spun}");

    {
        var r1 = thread.spawn(a, .{}, rw_work, .{ &s, 4000 as u32 }) catch |err| return err;
        var r2 = thread.spawn(a, .{}, rw_work, .{ &s, 4000 as u32 }) catch |err| { r1.deinit(); return err; };
        var r3 = thread.spawn(a, .{}, rw_work, .{ &s, 4000 as u32 }) catch |err| { r2.deinit(); r1.deinit(); return err; };
        var r4 = thread.spawn(a, .{}, rw_work, .{ &s, 4000 as u32 }) catch |err| { r3.deinit(); r2.deinit(); r1.deinit(); return err; };
        r4.deinit();
        r3.deinit();
        r2.deinit();
        r1.deinit();
    }
    const ok: []const u8 = if (s.bad_reads.load(.seq_cst) == 0) "ok" else "BAD";
    io.println($"rw {s.rw.value} readers {ok}");

    var q = Queue{};
    {
        var c = thread.spawn(a, .{}, consumer, .{&q}) catch |err| return err;
        var p = thread.spawn(a, .{}, producer, .{&q}) catch |err| { c.deinit(); return err; };
        p.deinit();
        c.deinit();
    }
    var g = Gate{};
    gate_for_once = &g;
    const failed_with: ?anyerror = finish: { // 函数返回以后全局里不能留着局部的地址（S031）
        g.wg.add(8);
        for (0..8) |_| {
            var t = thread.spawn(a, .{}, gated, .{&g}) catch |err| break :finish err;
            t.detach();
        }
        g.wg.wait();
        io.println($"cond {q.taken} sem max<=2 {g.max.load(.seq_cst) <= 2}");
        for (0..3) |_| {
            var t = thread.spawn(a, .{}, at_barrier, .{&g}) catch |err| break :finish err;
            t.detach();
        }
        g.latch.wait();
        var e = sync.Event{};
        {
            var t = thread.spawn(a, .{}, set_later, .{&e}) catch |err| break :finish err;
            e.wait();
            t.deinit();
        }
        const ev: []const u8 = if (e.is_set()) "ok" else "BAD";
        io.println($"wg 8 once {g.inits.load(.seq_cst)} barrier {g.rounds.load(.seq_cst)} latch ok event {ev}");
        var m = sync.Mutex{};
        var held = m.lock();
        const try_again = m.try_lock() == null;
        const timed_out = m.lock_timeout(time.Duration.from_ms(5)) == null;
        held.deinit();
        io.println($"timeout {try_again} {timed_out}");
        break :finish null;
    };
    gate_for_once = null;
    if (failed_with) |failure| return failure;
}
