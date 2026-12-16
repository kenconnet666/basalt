// 无锁结构（std.md 第 2.2.5 节）：MpmcQueue（四个生产者、四个消费者，一个不丢、不重）、SpscRing（顺序不乱）、
// MpscQueue（侵入式，四个生产者一个消费者）、AtomicStack（四个线程抢着弹出、改、压回，节点一个不少）
// #output: mpmc 40000 sum 799980000 full false empty true
// #output: spsc 100000 in order true
// #output: mpsc 40000 sum 799980000
// #output: stack 1000 nodes, bumps 80000
// #release
import std.io;
import std.core.mem;
import std.thread.sync;
import std.thread;

// ---- MpmcQueue
var mpmc: sync.MpmcQueue(u64) = undefined;
var popped: u64 = 0;
var popped_sum: u64 = 0;

fn mpmc_producer(id: u64) void {
    for (0..10000) |i| {
        const v = id * 10000 + i as u64;
        while (!mpmc.push(v)) #spin_hint(); // 满了：等消费者
    }
}

fn mpmc_consumer() void {
    while (#atomic_load(&popped, .relaxed) < 40000) {
        if (mpmc.pop()) |v| {
            _ = #atomic_rmw(&popped_sum, .add, v, .relaxed);
            _ = #atomic_rmw(&popped, .add, 1, .relaxed);
        } else {
            #spin_hint();
        }
    }
}

// ---- SpscRing
var ring: sync.SpscRing(u32) = undefined;
var in_order = true;
var received: u32 = 0;

fn spsc_producer() void {
    for (0..100000) |i| {
        while (!ring.push(i as u32)) #spin_hint();
    }
}

fn spsc_consumer() void {
    var want: u32 = 0;
    while (want < 100000) {
        if (ring.pop()) |v| {
            if (v != want) in_order = false;
            want += 1;
        } else {
            #spin_hint();
        }
    }
    received = want;
}

// ---- MpscQueue：节点放在生产者自己的数组里
const Q = sync.MpscQueue(u64);
var mpsc: Q = undefined;
var nodes: [4][10000]Q.Node = undefined;

fn mpsc_producer(id: usize) void {
    for (0..10000) |i| {
        nodes[id][i] = .{ .value = (id * 10000 + i) as u64 };
        mpsc.push(&nodes[id][i]);
    }
}

// ---- AtomicStack：1000 个节点在栈里，四个线程抢着弹出、加一、压回
const S = sync.AtomicStack(u32);
var stack: S = .{};
var pool: [1000]S.Node = undefined;
var bumps: u32 = 0;

fn stack_worker() void {
    var done: u32 = 0;
    while (done < 20000) {
        if (stack.pop()) |n| {
            n.value += 1;
            stack.push(n);
            done += 1;
        }
    }
    _ = #atomic_rmw(&bumps, .add, done, .relaxed);
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();

    mpmc = sync.MpmcQueue(u64).init(a, 1000) catch |err| return err; // 取整到 1024
    var ts: [8]thread.Thread(void) = undefined;
    for (0..4) |i| ts[i] = thread.spawn(a, .{}, mpmc_producer, .{i as u64}) catch |err| { mpmc.deinit(a); return err; };
    for (4..8) |i| ts[i] = thread.spawn(a, .{}, mpmc_consumer, .{}) catch |err| { mpmc.deinit(a); return err; };
    for (&ts) |*t| t.join();
    var small = sync.MpmcQueue(u64).init(a, 2) catch |err| { mpmc.deinit(a); return err; };
    _ = small.push(1);
    _ = small.push(2);
    const full = small.push(3);
    _ = small.pop();
    _ = small.pop();
    io.println($"mpmc {popped} sum {popped_sum} full {full} empty {small.pop() == null}");

    ring = sync.SpscRing(u32).init(a, 64) catch |err| { small.deinit(a); mpmc.deinit(a); return err; };
    const failed_with: ?anyerror = finish: {
        var p = thread.spawn(a, .{}, spsc_producer, .{}) catch |err| break :finish err;
        var c = thread.spawn(a, .{}, spsc_consumer, .{}) catch |err| break :finish err;
        p.join();
        c.join();
        io.println($"spsc {received} in order {in_order}");

        mpsc.init();
        var ps: [4]thread.Thread(void) = undefined;
        for (&ps, 0..) |*t, i| t.* = thread.spawn(a, .{}, mpsc_producer, .{i}) catch |err| break :finish err;
        var got: u64 = 0;
        var sum: u64 = 0;
        while (got < 40000) {
            if (mpsc.pop()) |n| {
                got += 1;
                sum += n.value;
            }
        }
        for (&ps) |*t| t.join();
        io.println($"mpsc {got} sum {sum}");

        for (&pool) |*n| {
            n.* = .{ .value = 0 };
            stack.push(n);
        }
        var ws: [4]thread.Thread(void) = undefined;
        for (&ws) |*t| t.* = thread.spawn(a, .{}, stack_worker, .{}) catch |err| break :finish err;
        for (&ws) |*t| t.join();
        var count: u32 = 0;
        var total: u32 = 0;
        while (stack.pop()) |n| {
            count += 1;
            total += n.value;
        }
        io.println($"stack {count} nodes, bumps {total}");
        _ = bumps;
        break :finish null;
    };
    ring.deinit(a);
    small.deinit(a);
    mpmc.deinit(a);
    if (failed_with) |failure| return failure;
}
