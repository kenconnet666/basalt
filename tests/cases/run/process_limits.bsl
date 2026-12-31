// process.run 的限时和取消：它起的后台进程还拿着管道的也管得住（原来子进程一退就不限了，等到孙子也退）；一起跑的多过常驻
// 线程时别的活照样走得动（原来一个限时的占一个线程）；取消了的连子进程一起结束、给 error.canceled（原来等它自己结束、当成正常）
// #output: orphan: true
// #output: many: true
// #output: canceled: canceled
// #output: soon: true
// #output: input: 5 code 3
// #not: wasm32, runner（wasm 没有子进程；模拟器里自己起不了自己）
import std.core.mem;
import std.core.time.{Instant};
import std.heap;
import std.io;
import std.io.process;

pub fn main() !u8 {
    const a = heap.gpa();
    const args = (try process.args(a)).list;
    if (args.len > 1) return child(a, args[0], args[1]);
    try io.run(|fs| => parent(fs, a, args[0]));
    return 0;
}

fn child(a: mem.Allocator, me: []const u8, what: []const u8) !u8 {
    const fs = io.blocking();
    if (what == "nap") try fs.sleep(.from_secs(8));
    if (what == "leave") _ = try process.spawn(fs, .{ .argv = &.{ me, "nap" } }); // 拿着我们的管道
    if (what == "count") {
        const text = try io.stdin().read_all(a);
        io.println($"{text.len}");
        return 3;
    }
    return 0;
}

fn parent(fs: io.Io, a: mem.Allocator, me: []const u8) !void {
    var orphan = try process.run(fs, a, .{ .argv = &.{ me, "leave" } }, .{ .timeout = .from_ms(700) });
    defer orphan.deinit(a);
    io.println($"orphan: {orphan.timed_out}");

    var many = io.Group.init(fs, a);
    defer many.deinit();
    for _ in [0..40) {
        try many.spawn(|| => {
            var r = process.run(fs, a, .{ .argv = &.{ me, "nap" } }, .{ .timeout = .from_secs(30) }) catch return;
            r.deinit(a);
        });
    }
    try fs.sleep(.from_ms(1000));
    const began = Instant.now();
    _ = try fs.stat(me); // 要交给常驻线程的
    io.println($"many: {began.elapsed().ms() < 1500}");
    const stop = Instant.now();
    many.cancel();
    many.wait();
    var one = io.Group.init(fs, a);
    defer one.deinit();
    try one.spawn(|| => {
        var r = process.run(fs, a, .{ .argv = &.{ me, "nap" } }, .{}) catch |e| { io.println($"canceled: {e}"); return; };
        r.deinit(a);
    });
    try fs.sleep(.from_ms(200));
    one.cancel();
    one.wait();
    io.println($"soon: {stop.elapsed().ms() < 5000}");

    var counted = try process.run(fs, a, .{ .argv = &.{ me, "count" } }, .{ .input = "hello", .timeout = .from_secs(20) });
    defer counted.deinit(a);
    io.println($"input: {counted.stdout.trim()} code {counted.code}");
}
