// 几个线程一起 panic：只有先到的那个写报告，写完进程就退，调用栈不混在一起（std/diag/runtime/turn.bsl）。起自己当子进程，数它写了几份
// #not: wasm32, runner（wasm 没有子进程；模拟器里自己起不了自己）
// #output: ended with 101, 1 report, 1 stack
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;
import std.thread;

var ready: u32 = 0;

fn fall(all: u32) void {
    _ = #atomic_rmw(&ready, .add, 1, .acq_rel);
    while (#atomic_load(&ready, .acquire) < all) {} // 等齐了一起倒
    #panic("all of them at once");
}

pub fn main() !void {
    const a = heap.gpa();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) {
        var ts: [4]thread.Thread(void) = undefined;
        for *t in &ts { t.* = try thread.spawn(a, .{}, fall, .{ts.len as u32}); }
        for *t in &ts { t.join(); }
        return;
    }
    const exe = (try process.exe_path(a)).!;
    defer mem.free(a, exe);
    var r = try process.run(io.blocking(), a, .{ .argv = &.{ exe, "fall" } });
    defer r.deinit(a);
    const reports = r.stderr.count("panic: all of them at once");
    io.println($"ended with {r.code}, {reports} report, {r.stderr.count("stack trace:")} stack");
}
