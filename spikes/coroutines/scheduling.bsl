// 性能对照，计时不含进程启动。每个结果都验证。
import std.io;
import std.core.mem;
import std.core.time;
import std.core.co;
import std.thread;

@inline(.never)
async fn numbers(n: u32) co.Gen(u32) {
    for i in [0..n) { yield i as u32; }
}

fn emit(n: u32, out: *u32) void {
    for i in [0..n) {
        out.* = i as u32;
        co.yield_now() catch return;
    }
}

fn switches(stack: bool, n: u32) u64 {
    var sum: u64 = 0;
    const start = time.Instant.now();
    if (stack) {
        var value: u32 = 0;
        var job = co.spawn(.{}, emit, .{ n, &value }) catch unreachable;
        for _ in [0..n) { job.resume(); sum += value; }
        job.resume();
        if (!job.is_done()) unreachable;
        job.deinit();
    } else {
        var g = numbers(n);
        while (g.next()) |x| sum += x;
        g.deinit();
    }
    const elapsed = start.elapsed().ns;
    if (sum != (n as u64) * (n - 1) / 2) unreachable;
    return elapsed;
}

@inline(.never)
async fn trivial(v: u32) co.Task(u32) {
    return v + 1;
}

@inline(.never)
fn work(v: u32) u32 {
    return v + 1;
}

fn life(mode: u32, n: u32) u64 {
    const a = mem.c_allocator();
    var sum: u64 = 0;
    const start = time.Instant.now();
    for i in [0..n) {
        const v = i as u32;
        if (mode == 0) {
            var t = trivial(v);
            sum += t.run();
        } else if (mode == 1) {
            var t = co.spawn(.{}, work, .{v}) catch unreachable;
            t.resume();
            sum += t.result();
            t.deinit();
        } else {
            var t = thread.spawn(a, .{}, work, .{v}) catch unreachable;
            sum += t.join();
        }
    }
    const elapsed = start.elapsed().ns;
    if (sum != (n as u64) * (n + 1) / 2) unreachable;
    return elapsed;
}

const Job = struct { fs: io.Io, ms: u64, cycles: u32, count: u32 = 0 };

async fn task(j: *Job) co.Task(void) {
    for _ in [0..j.cycles) {
        await io.sleep_op(j.fs, .from_ms(j.ms)) catch unreachable;
        _ = #atomic_rmw(&j.count, .add, 1, .relaxed);
    }
}

fn fiber(j: *Job) void {
    for _ in [0..j.cycles) {
        j.fs.sleep(.from_ms(j.ms)) catch unreachable;
        _ = #atomic_rmw(&j.count, .add, 1, .relaxed);
    }
}

fn batch(fs: io.Io, stack: bool, n: u32, ms: u64, cycles: u32) u64 {
    var j = Job{ .fs, .ms, .cycles };
    var g = io.Group.init(fs, mem.c_allocator());
    const start = time.Instant.now();
    if (stack) {
        for _ in [0..n) { g.spawn(fiber, .{&j}) catch unreachable; }
    } else {
        for _ in [0..n) { g.spawn(task, .{&j}) catch unreachable; }
    }
    g.wait();
    const elapsed = start.elapsed().ns;
    if (j.count != n * cycles) unreachable;
    return elapsed;
}

fn pause_for_sample(msg: []const u8) void {
    io.println(msg);
    io.stdout().flush() catch unreachable;
    var buf: [1]u8 = undefined;
    if ((io.stdin().read(&buf) catch unreachable) != 1) unreachable;
}

const Gate = struct { fs: io.Io, ready: u32 = 0, open: u32 = 0 };

async fn sleep_task(g: *Gate) co.Task(void) {
    g.ready += 1;
    await io.futex_wait_op(g.fs, &g.open, 0);
}

fn sleep_fiber(g: *Gate) void {
    g.ready += 1;
    g.fs.futex_wait(&g.open, 0);
}

fn memory(fs: io.Io, stack: bool) void {
    var gate = Gate{ .fs };
    var group = io.Group.init(fs, mem.c_allocator());
    pause_for_sample("baseline");
    for _ in [0..1024) {
        if (stack) group.spawn(sleep_fiber, .{&gate}) catch unreachable else group.spawn(sleep_task, .{&gate}) catch unreachable;
    }
    while (gate.ready != 1024) fs.sleep(.from_ms(1)) catch unreachable;
    pause_for_sample("held");
    gate.open = 1;
    fs.futex_wake(&gate.open, true);
    group.wait();
    pause_for_sample("drained");
}

fn run(fs: io.Io, stack: bool, mem_only: bool) void {
    if (mem_only) { memory(fs, stack); return; }
    for i in [0..10) {
        const fast = batch(fs, stack, 256, 0, 8);
        const few = batch(fs, stack, 32, 5, 1);
        const many = batch(fs, stack, 1024, 5, 1);
        io.println($"timers {i} {fast} {few} {many}");
    }
}

pub fn main() void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch unreachable;
    if (args.list.len < 2) #panic("expected a benchmark mode");
    const mode = args.list[1];
    if (mode != "switch" and mode != "task" and mode != "fiber" and mode != "small") #panic("unknown benchmark mode");
    if (mode == "switch") {
        for i in [0..10) {
            const first = i % 2 == 0;
            const x = switches(first, 1000000);
            const y = switches(!first, 1000000);
            const a0 = life(0, 10000);
            const a1 = life(1, 10000);
            const a2 = life(2, 128);
            const few = batch(io.blocking(), true, 32, 5, 1);
            io.println($"switch {i} {if (first) y else x} {if (first) x else y} {a0} {a1} {a2} {few}");
        }
    } else {
        var ev = io.Evented.init(a, .{ .stack_size = if (mode == "small") 32 * 1024 else 256 * 1024 }) catch unreachable;
        ev.run(run, .{ ev.io(), mode != "task", args.list.len > 2 });
        ev.deinit();
        if (args.list.len > 2) pause_for_sample("closed");
    }
    args.deinit(a);
}
