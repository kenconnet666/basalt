// TicketLock（公平的自旋锁：先来先得）、RecursiveMutex（同一个线程能重复拿，拿几次放几次）、Mutex.try_lock_raw；
// ByteLock（1 字节、睡在停车表上）、BitLock（借整数里的一位，别的位照常用）、QueueLock（MCS，节点由调用方给）
// #output: ticket 40000 try true false
// #output: recursive depth 3 then 0 other false true
// #output: raw true false
// #output: byte 1 80000 per-object 40000 try true false timeout true
// #output: bit 40000 low bits 12345 try true false
// #output: queue true 40000 try true false
// #release
import std.io;
import std.core.mem;
import std.thread.sync;
import std.thread;
import std.core.time;

var ticket: sync.TicketLock = .{};
var count: u32 = 0;

fn bump() void {
    for (0..10000) |_| {
        var g = ticket.lock();
        defer g.deinit();
        count += 1;
    }
}

var rec: sync.RecursiveMutex = .{};

fn try_from_other(out: *bool) void {
    if (rec.try_lock()) |g| {
        var gg = g;
        gg.deinit();
        out.* = true;
    } else {
        out.* = false;
    }
}

// 别的线程试着拿 rec（拿到就马上放）
fn other_can_lock(a: mem.Allocator) bool {
    var got = false;
    var t = thread.spawn(a, .{}, try_from_other, .{&got}) catch return false;
    t.join();
    return got;
}

// ByteLock：一把大家抢的，和每个对象一把的（16 把、轮着拿）
var byte_lock: sync.ByteLock = .{};
var byte_count: u32 = 0;
var objects: [16]Obj = #zero([16]Obj);

const Obj = struct {
    lock: sync.ByteLock,
    hits: u32,
};

fn byte_bump(id: usize) void {
    for (0..20000) |i| {
        var g = byte_lock.lock();
        defer g.deinit();
        byte_count += 1;
        _ = i;
    }
    for (0..10000) |i| {
        const o = &objects[(i + id) % objects.len];
        var g = o.lock.lock();
        defer g.deinit();
        o.hits += 1;
    }
}

// BitLock：最高位当锁，低位存着别的东西（不动）；计数放在另一个变量里
var bit_word: u32 = 12345;
var bit_count: u32 = 0;
const Bit = sync.BitLock(u32, 31);

fn bit_bump() void {
    for (0..10000) |_| {
        var g = Bit.lock(&bit_word);
        defer g.deinit();
        bit_count += 1;
    }
}

var queue: sync.QueueLock = .{};
var queue_count: u32 = 0;

fn queue_bump() void {
    for (0..10000) |_| {
        var node: sync.QueueLock.Node = .{};
        var g = queue.lock(&node);
        defer g.deinit();
        queue_count += 1;
    }
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var ts: [4]thread.Thread(void) = undefined;
    for (&ts) |*t| t.* = thread.spawn(a, .{}, bump, .{}) catch |err| return err;
    for (&ts) |*t| t.join();
    const free = if (ticket.try_lock()) |g| blk: {
        var gg = g;
        gg.deinit();
        break :blk true;
    } else false;
    var held = ticket.lock();
    const busy = ticket.try_lock() == null;
    held.deinit();
    io.println($"ticket {count} try {free} {!busy}");

    // 同一个线程拿三次（套着）：深度 3；放三次以后别的线程才拿得到
    var g1 = rec.lock();
    var g2 = rec.lock();
    var g3 = rec.lock();
    const depth = rec.depth;
    const other_while_held = other_can_lock(a);
    g3.deinit();
    g2.deinit();
    g1.deinit();
    const other_after = other_can_lock(a);
    io.println($"recursive depth {depth} then {rec.depth} other {other_while_held} {other_after}");

    var m: sync.Mutex = .{};
    const first = m.try_lock_raw();
    const second = m.try_lock_raw();
    m.unlock();
    io.println($"raw {first} {second}");
    small_locks(a) catch |err| return err;
}

fn small_locks(a: mem.Allocator) anyerror!void {
    var ts: [4]thread.Thread(void) = undefined;
    for (&ts, 0..) |*t, i| t.* = thread.spawn(a, .{}, byte_bump, .{i}) catch |err| return err;
    for (&ts) |*t| t.join();
    var per_object: u32 = 0;
    for (objects) |o| per_object += o.hits;
    const b_free = if (byte_lock.try_lock()) |g| blk: {
        var gg = g;
        gg.deinit();
        break :blk true;
    } else false;
    var held = byte_lock.lock();
    const b_busy = byte_lock.try_lock() == null;
    const timed_out = byte_lock.lock_timeout(time.Duration.from_ms(20)) == null;
    held.deinit();
    io.println($"byte {#size_of(sync.ByteLock)} {byte_count} per-object {per_object} try {b_free} {!b_busy} timeout {timed_out}");

    for (&ts) |*t| t.* = thread.spawn(a, .{}, bit_bump, .{}) catch |err| return err;
    for (&ts) |*t| t.join();
    const bit_free = if (Bit.try_lock(&bit_word)) |g| blk: {
        var gg = g;
        gg.deinit();
        break :blk true;
    } else false;
    var bheld = Bit.lock(&bit_word);
    const bit_busy = Bit.try_lock(&bit_word) == null;
    bheld.deinit();
    io.println($"bit {bit_count} low bits {bit_word} try {bit_free} {!bit_busy}");

    for (&ts) |*t| t.* = thread.spawn(a, .{}, queue_bump, .{}) catch |err| return err;
    for (&ts) |*t| t.join();
    var n1: sync.QueueLock.Node = .{};
    var n2: sync.QueueLock.Node = .{};
    const q_free = if (queue.try_lock(&n1)) |g| blk: {
        var gg = g;
        gg.deinit();
        break :blk true;
    } else false;
    var qheld = queue.lock(&n1);
    const q_busy = queue.try_lock(&n2) == null;
    qheld.deinit();
    io.println($"queue {#size_of(sync.QueueLock) == #size_of(usize)} {queue_count} try {q_free} {!q_busy}"); // 一个指针
}
