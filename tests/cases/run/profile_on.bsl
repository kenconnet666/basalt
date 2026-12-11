// std.core.prof 开了 --profile（第八批）：编进 Tracy 的客户端（runtime/third_party/tracy），区段、帧、曲线、消息报过去；
// std 自己报线程名（thread.spawn 的 .name）和 mem.Gpa 的分配、日志的每一行当消息报过去；没有界面连上时照常跑完
// #output: info: logged to tracy too
// #profile
// #output: child 42
// #output: sum 4950
import std.core.io;
import std.core.prof;
import std.core.thread;
import std.core.mem;
import std.core.log;

fn child(n: u32) u32 {
    var z = prof.zone(#src(), "child");
    defer z.deinit();
    return n * 2;
}

pub fn main() !void {
    log.output = io.stdout(); // 用例比对标准输出
    log.info("logged to tracy too");
    prof.thread_name("main");
    const a = mem.gpa();
    const xs = try mem.alloc(a, u32, 100);
    defer mem.free(a, xs);
    var s: u32 = 0;
    {
        var z = prof.zone(#src(), "sum");
        defer z.deinit();
        for (xs, 0..) |*x, i| x.* = i as u32;
        for (xs) |x| s += x;
    }
    var t = try thread.spawn(a, .{ .name = "worker" }, child, .{21 as u32});
    const r = t.join();
    prof.plot("sum", s as f64);
    prof.message("done");
    prof.frame();
    io.print($"child {r}\nsum {s}\n");
}
