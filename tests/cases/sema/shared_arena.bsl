//*
S121：一块区（Arena）的分配器交给几个线程同时用——Arena 不加锁，两个线程一起要内存会切到同一段。
*//
import std.core.collections.{List};
import std.core.mem;
import std.heap;
import std.thread;
import std.thread.tasks;

fn count(a: mem.Allocator, n: u32) void {
    var xs: List(u32) = .init(a);
    defer xs.deinit();
    for i in [0..n) { xs.push(i); }
}

pub fn main() !void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    var all = List(thread.Thread(void)).init(a);
    for i in [0 as u32..4) {
        all.push(try thread.spawn(a, .{}, count, .{ a, i })); // #error(S121): 'a' is one arena's memory handed to every thread this loop starts, and an Arena has no lock
        all.push(try thread.spawn(a, .{}, count, .{ arena.allocator(), i })); // #error(S121): 'arena' is one arena's memory
        all.push(try thread.spawn(a, .{}, |n: u32| => count(a, n), .{i})); // #error(S121): handed to every thread this loop starts
        all.push(try thread.spawn(a, .{}, count, .{ heap.gpa(), i })); // 带锁的
    }
    for *t in all.items { t.join(); }
    for i in [0 as u32..2) { // 这一轮里自己等完：没有同时
        var t = try thread.spawn(a, .{}, count, .{ a, i });
        t.join();
    }
    var one = try thread.spawn(heap.gpa(), .{}, count, .{ a, 3 }); // 整块交给一个线程
    one.join();
    const pool = try tasks.Pool.init(heap.gpa(), .{});
    defer pool.deinit();
    tasks.parallel_for(pool, 100, .{}, |r| => count(a, r.start as u32)); // #error(S121): handed to the threads this runs on
    tasks.parallel_for(pool, 100, .{}, |r| => { // 各有各的一块
        var own = mem.Arena.init(heap.gpa());
        defer own.deinit();
        count(own.allocator(), r.start as u32);
    });
}
