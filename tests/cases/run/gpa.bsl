// 通用分配器 heap.Gpa（std.md 第 5 节，自己写）：每种大小都对（1..9000，跨过分档和直接找系统的边界）、写满不串；
// 几个线程一起分配放回；一个线程分配、另一个放回，收回来再用；同一档里原地改大小
// #output: sizes 9000 ok
// #output: threads 3 ok
// #output: cross 1000 ok
// #output: resize true false
import std.io;
import std.core.mem;
import std.heap;
import std.thread;
import std.thread.sync;

fn churn(a: mem.Allocator, seed: u32, done: *sync.Locked(u32)) anyerror!void {
    var s = seed;
    var ptrs: [200][]u8 = undefined;
    for (0..10) |_| {
        for (&ptrs) |*p| {
            s = s *% 1103515245 +% 12345;
            const n = (s >> 16) % 3000 + 1;
            p.* = mem.alloc(a, u8, n) catch |err| return err;
            mem.set(p.*, (n % 251) as u8);
        }
        for (ptrs) |p| {
            for (p) |b| if (b != (p.len % 251) as u8) return error.corrupt;
            mem.free(a, p);
        }
    }
    var g = done.lock();
    g.value.* += 1;
    g.deinit();
}

fn release_all(a: mem.Allocator, xs: [][]u32) void {
    for (xs) |x| mem.free(a, x);
}

pub fn main() anyerror!void {
    const a = heap.gpa();
    // 每种大小：同时拿着全部，写满以后再查（块大小算小了就会串）
    const all = mem.alloc(a, []u8, 9000) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        for (all, 0..) |*p, i| {
            p.* = mem.alloc(a, u8, i + 1) catch |err| break :finish err;
            mem.set(p.*, ((i + 1) % 253) as u8);
        }
        var ok = true;
        for (all) |p| {
            for (p) |b| if (b != (p.len % 253) as u8) {
                ok = false;
            };
            mem.free(a, p);
        }
        io.println($"sizes {all.len} {if (ok) "ok" else "BAD"}");

        var done = sync.Locked(u32){ .value = 0 };
        var t1 = thread.spawn(a, .{}, churn, .{ a, 1 as u32, &done }) catch |err| break :finish err;
        var t2 = thread.spawn(a, .{}, churn, .{ a, 2 as u32, &done }) catch |err| break :finish err;
        var t3 = thread.spawn(a, .{}, churn, .{ a, 3 as u32, &done }) catch |err| break :finish err;
        t1.join() catch |err| break :finish err;
        t2.join() catch |err| break :finish err;
        t3.join() catch |err| break :finish err;
        io.println($"threads {done.value} ok");

        var xs: [1000][]u32 = undefined;
        for (&xs, 0..) |*x, i| x.* = mem.alloc(a, u32, i % 50 + 1) catch |err| break :finish err;
        var t4 = thread.spawn(a, .{}, release_all, .{ a, xs[0..] }) catch |err| break :finish err; // 别的线程放回
        t4.join();
        for (&xs, 0..) |*x, i| x.* = mem.alloc(a, u32, i % 50 + 1) catch |err| break :finish err; // 收回来再用
        for (xs) |x| mem.free(a, x);
        io.println($"cross {xs.len} ok");

        const p = mem.alloc(a, u8, 20) catch |err| break :finish err;
        const same = a.resize(p.ptr, 20, 30, 1); // 32 字节那档：原地就行
        const other = a.resize(p.ptr, 20, 100, 1);
        mem.free(a, p);
        io.println($"resize {same} {other}");
        break :finish null;
    };
    mem.free(a, all);
    if (failed_with) |failure| return failure;
}
