// TicketLock（公平的自旋锁：先来先得）、RecursiveMutex（同一个线程能重复拿，拿几次放几次）、Mutex.try_lock_raw
// #output: ticket 40000 try true false
// #output: recursive depth 3 then 0 other false true
// #output: raw true false
// #release
import std.core.io;
import std.core.mem;
import std.core.sync;
import std.core.thread;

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

pub fn main() !void {
    const a = mem.c_allocator();
    var ts: [4]thread.Thread(void) = undefined;
    for (&ts) |*t| t.* = try thread.spawn(a, .{}, bump, .{});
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
}
