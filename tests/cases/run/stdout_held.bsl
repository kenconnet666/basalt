// 标准输出接在管道上：攒着写（2027-01-02：Windows 上原来一行一次系统调用，一百万行 19.8 秒，攒着 0.3 秒），攒着的什么时候出去——
// 歇下来就看得见、和标准错误 / 子进程的先后不乱、退出和 panic 不丢、崩在写的半路上也不卡死；几个线程一起写，一行还是一行
// #not: wasm32, runner
// #output: resting: one, before it ended
// #output: in order: a b c d e
// #output: exit: left 3
// #output: panic: said it | 101
// #output: crash: said it | reported
// #output: threads: 8000 lines, each whole and in order
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.time;
import std.heap;
import std.io;
import std.io.process;
import std.thread;

fn child(what: []const u8) !void {
    switch (what) {
        "resting" => { io.println("one"); thread.sleep(.from_secs(5)); },
        "order" => {
            io.println("a");
            io.eprintln("b");
            io.println("c");
            var c = try process.spawn(io.blocking(), process.shell("echo d"));
            _ = c.wait(io.blocking());
            io.println("e");
        },
        "exit" => { io.println("left"); process.exit(3); },
        "panic" => { io.println("said it"); #panic("on purpose"); },
        "crash" => {
            io.println("said it");
            const nowhere = #ptr_from_int([*]const u8, 64);
            io.stdout().write(nowhere[0..10]) catch {};
        },
        "threads" => {
            var all: [8]thread.Thread(void) = undefined;
            for *t, n in &all, [0 as u32..) {
                t.* = try thread.spawn(heap.gpa(), .{}, |k: u32| => {
                    for i in [0 as u32..1000) { io.println($"{k} {i} the end"); }
                }, .{n});
            }
            for *t in &all { t.join(); }
        },
        else => {}
    }
}

fn words(@arena a: mem.Allocator, s: []const u8) []const u8 {
    var got = List([]const u8).init(a);
    for w in s.split_whitespace() { got.push(w); }
    return got.items.join(a, " ");
}

pub fn main() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const args = (try process.args(a)).list;
    if (args.len > 1) return child(args[1]);
    const fs = io.blocking();
    const me = (try process.exe_path(a)).!;

    var c = try process.spawn(fs, .{ .argv = &.{ me, "resting" }, .stdout = .pipe });
    const began = time.Instant.now();
    var buf: [16]u8 = undefined;
    const n = try c.stdout.!.read(fs, &buf);
    io.println($"resting: {buf[0..n].trim()}, {if (began.elapsed() < .from_secs(4)) "before it ended" else "only when it ended"}");
    c.kill(fs);
    _ = c.wait(fs);
    c.stdout.!.close(fs);

    const order = try process.run(fs, a, .{ .argv = &.{ me, "order" }, .stderr = .stdout });
    io.println($"in order: {words(a, order.stdout)}");
    const left = try process.run(fs, a, .{ .argv = &.{ me, "exit" } });
    io.println($"exit: {words(a, left.stdout)} {left.code}");
    const p = try process.run(fs, a, .{ .argv = &.{ me, "panic" } });
    io.println($"panic: {words(a, p.stdout)} | {p.code}");
    const x = try process.run(fs, a, .{ .argv = &.{ me, "crash" } }, .{ .timeout = .from_secs(30) });
    io.println($"crash: {words(a, x.stdout)} | {if (x.timed_out) "stuck" else if (x.stderr.len > 0 and x.code != 0) "reported" else "nothing said"}");

    const t = try process.run(fs, a, .{ .argv = &.{ me, "threads" } });
    var next: [8]u32 = #splat([8]u32, 0);
    var good: u32 = 0;
    for line in t.stdout.lines() {
        var parts = line.split(" ");
        const k = try fmt.parse_int(usize, parts.next() ?? "");
        const i = try fmt.parse_int(u32, parts.next() ?? "");
        if (next[k] == i and line.ends_with(" the end")) { next[k] += 1; good += 1; }
    }
    io.println($"threads: {good} lines, {if (good == 8000) "each whole and in order" else "broken"}");
}
