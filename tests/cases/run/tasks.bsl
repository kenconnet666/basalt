// 任务池（std.md 第 3.1 节）：结构化的任务组（函数 + 参数元组、await 拿结果、块结束时全部做完）、任务里再起任务、
// parallel_for 切块并行；threads = 0 时就地按顺序跑；块里出错时取消、把错误交出去；没人 wait 的任务的错误算组的（task_failed）；
// 取消往里传（任务里起的组看得到外面的组取消了）
// #output: group 55 832040 fib 832040
// #output: parallel 1000000 499999500000
// #output: inline 1+2+3
// #output: error boom
// #output: unobserved task_failed observed none
// #output: cancel outer 0 nested 0
// #output: priority hhnnl
import std.core.io;
import std.core.mem;
import std.core.tasks;
import std.core.atomic;
import std.core.sync;

fn sum_to(n: u64) u64 {
    var s: u64 = 0;
    for (0 .. n + 1) |i| s += i;
    return s;
}

fn fib_seq(n: u32) u64 {
    return if (n < 2) n else fib_seq(n - 1) + fib_seq(n - 2);
}

// 任务里再起任务（嵌套的组）
fn fib_par(pool: *tasks.Pool, n: u32) u64 {
    if (n < 20) return fib_seq(n);
    var r: u64 = 0;
    tasks.group(pool) |g| {
        const x = g.spawn(fib_par, .{ pool, n - 1 }) catch return 0; // 贴进来的块里 return 是从 fib_par 返回
        const y = fib_par(pool, n - 2);
        r = x.wait() + y;
    } catch {};
    return r;
}

var order: [3]u8 = .{ 0, 0, 0 };
var next: usize = 0;

fn note(c: u8) void {
    order[next] = c;
    next += 1;
}

fn fails(x: u32) !u32 {
    if (x == 2) return error.boom;
    return x;
}

fn run_failing(pool: *tasks.Pool) !void {
    try tasks.group(pool) |g| {
        const a = try g.spawn(fails, .{1 as u32});
        const b = try g.spawn(fails, .{2 as u32});
        _ = try a.wait();
        _ = try b.wait();
    };
}

pub fn main() !void {
    const a = mem.c_allocator();
    var pool = try tasks.Pool.init(a, .{ .threads = 3 });
    defer pool.deinit();
    var r1: u64 = 0;
    var r2: u64 = 0;
    try tasks.group(pool) |g| {
        const x = try g.spawn(sum_to, .{10 as u64});
        const y = try g.spawn(fib_seq, .{30 as u32});
        r1 = x.wait();
        r2 = y.wait();
    };
    io.println($"group {r1} {r2} fib {fib_par(pool, 30)}");

    const n: usize = 1000000;
    var total: atomic.Atomic(u64) = .{};
    var touched: atomic.Atomic(u64) = .{};
    tasks.parallel_for(pool, n, .{ .min_range = 1000 }, |r| {
        var s: u64 = 0;
        for (r.start..r.end) |i| s += i as u64;
        _ = total.fetch_add(s, .relaxed);
        _ = touched.fetch_add((r.end - r.start) as u64, .relaxed);
    });
    io.println($"parallel {touched.load(.seq_cst)} {total.load(.seq_cst)}");

    var solo = try tasks.Pool.init(a, .{ .threads = 0 }); // 就地按 spawn 的顺序跑
    defer solo.deinit();
    try tasks.group(solo) |g| {
        _ = try g.spawn(note, .{'1' as u8});
        _ = try g.spawn(note, .{'2' as u8});
        _ = try g.spawn(note, .{'3' as u8});
    };
    io.println($"inline {order[0..1]}+{order[1..2]}+{order[2..3]}");

    if (run_failing(pool)) |_| io.println("no error") else |e| io.println($"error {#error_name(e)}");

    // 没人 wait 的任务返回了错误：组交出 error.task_failed；wait 过的不算
    const unobserved: []const u8 = if (tasks.group(pool) |g| {
        if (g.spawn(fails, .{2 as u32})) |_| {} else |_| {}
    }) |_| "none" else |e| #error_name(e);
    const observed: []const u8 = if (tasks.group(pool) |g| {
        const f = g.spawn(fails, .{2 as u32}) catch return;
        if (f.wait()) |_| {} else |_| {}
    }) |_| "none" else |e| #error_name(e);
    io.println($"unobserved {unobserved} observed {observed}");

    // 取消往里传：外面的组取消了，任务里起的组没开始的任务不跑
    var ran = atomic.Atomic(u32){};
    tasks.group(solo) |outer| {
        outer.cancel();
        _ = try outer.spawn(inner_work, .{ solo, &ran });
    } catch {};
    var started = atomic.Atomic(u32){};
    tasks.group(solo) |outer| {
        _ = try outer.spawn(cancel_then_spawn, .{ solo, outer, &started });
    } catch {};
    io.println($"cancel outer {ran.load(.seq_cst)} nested {started.load(.seq_cst)}");
    try priorities(a);
}

// 优先级：一个线程的池子先被 gate 挡住，主线程排进普通、高、低的任务；放开以后那个线程按 高 → 普通 → 低 跑
// （主线程等 all_done 的时候不帮着跑，顺序只由那一个线程定）
var prio_log: [8]u8 = undefined;
var prio_n: usize = 0;

fn blocker(gate: *sync.Event) void {
    gate.wait();
}

fn mark(c: u8, last: ?*sync.Event) void {
    prio_log[prio_n] = c;
    prio_n += 1;
    if (last) |e| e.set();
}

fn priorities(a: mem.Allocator) !void {
    var one = try tasks.Pool.init(a, .{ .threads = 1 });
    defer one.deinit();
    var gate = sync.Event{};
    var all_done = sync.Event{};
    const no_event: ?*sync.Event = null;
    const done_event: ?*sync.Event = &all_done;
    var g = tasks.Group{ .pool = one };
    defer g.wait();
    _ = try g.spawn(blocker, .{&gate});
    _ = try g.spawn(mark, .{ 'n' as u8, no_event });
    _ = try g.spawn_with(.{ .priority = .high }, mark, .{ 'h' as u8, no_event });
    _ = try g.spawn_with(.{ .priority = .low }, mark, .{ 'l' as u8, done_event });
    _ = try g.spawn(mark, .{ 'n' as u8, no_event });
    _ = try g.spawn_with(.{ .priority = .high }, mark, .{ 'h' as u8, no_event });
    gate.set();
    all_done.wait();
    io.println($"priority {prio_log[0..prio_n]}");
}

fn inner_work(pool: *tasks.Pool, ran: *atomic.Atomic(u32)) void {
    _ = ran.fetch_add(1, .relaxed);
    _ = pool;
}

// 任务里先取消它所在的组，再起一个里面的组：里面的组看得到外面取消了，起的任务不跑
fn cancel_then_spawn(pool: *tasks.Pool, outer: *tasks.Group, started: *atomic.Atomic(u32)) void {
    outer.cancel();
    tasks.group(pool) |inner| {
        if (inner.spawn(inner_work, .{ pool, started })) |_| {} else |_| {}
    } catch {};
}
