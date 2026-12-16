// std.core.prof 开了 --profile（第八批）：编进 Tracy 的客户端（runtime/third_party/tracy），区段、帧、曲线、消息报过去；
// std 自己报线程名（thread.spawn 的 .name）和 heap.Gpa 的分配、日志的每一行当消息报过去、std.core.sync 的锁（等、拿到、试、放，
// 读写锁的读和写）、有栈协程的切换（纤程：协程里的区段跨过让出）；没有界面连上时照常跑完
// #output: info: logged to tracy too
// #profile
// #output: child 42
// #output: sum 4950
// #output: locks 3 true
// #output: steps 3
import std.io;
import std.core.co;
import std.thread.sync;
import std.core.prof;
import std.thread;
import std.core.mem;
import std.heap;
import std.diag.log;

fn child(n: u32) u32 {
    var z = prof.zone(#src(), "child");
    const exit_value: u32 = n * 2;
    z.deinit();
    return exit_value;
}

pub fn main() anyerror!void {
    log.output = io.stdout(); // 用例比对标准输出
    log.info("logged to tracy too");
    prof.thread_name("main");
    const a = heap.gpa();
    const xs = mem.alloc(a, u32, 100) catch |err| return err;
    var s: u32 = 0;
    {
        var z = prof.zone(#src(), "sum");
        for (xs, 0..) |*x, i| x.* = i as u32;
        for (xs) |x| s += x;
        z.deinit();
    }
    var t = thread.spawn(a, .{ .name = "worker" }, child, .{21 as u32}) catch |err| { mem.free(a, xs); return err; };
    const r = t.join();
    prof.plot("sum", s as f64);
    prof.message("done");
    prof.frame();
    io.print($"child {r}\nsum {s}\n");

    var m: sync.Mutex = .{};
    var rw: sync.RwLock = .{};
    var n: u32 = 0;
    {
        var g = m.lock();
        n += 1;
        g.deinit();
    }
    if (m.try_lock()) |held| {
        var g = held;
        g.deinit();
        n += 1;
    }
    {
        var w = rw.write();
        n += 1;
        w.deinit();
    }
    var rd = rw.read();
    const reading = rw.try_write() == null; // 有读的时候写不了
    rd.deinit();
    io.print($"locks {n} {reading}\n");

    var steps: u32 = 0;
    var c = co.spawn(.{}, walker, .{&steps}) catch |err| { mem.free(a, xs); return err; };
    while (!c.is_done()) {
        var z = prof.zone(#src(), "frame"); // resume 这边的区段：和协程里的各算各的
        c.resume();
        z.deinit();
    }
    io.print($"steps {steps}\n");
    c.deinit();
    mem.free(a, xs);
}

fn walker(steps: *u32) co.Error!void {
    var z = prof.zone(#src(), "walk"); // 跨过让出的区段
    for (0..3) |_| {
        steps.* += 1;
        co.yield_now() catch |err| { z.deinit(); return err; };
    }
    z.deinit();
}
