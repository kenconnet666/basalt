// 前台跑一个程序（process.run_foreground，std.md 第 3.3 节）：终端整个给它——读得到打的字，Ctrl+C 归它管，包着它的不死、拿得到退出码。
// 起在伪终端里自己包自己：outer 前台跑 inner；inner 读一行、抄回来，再等 Ctrl+C 自己收尾
// #not: wasm32, runner（wasm 没有子进程；模拟器里自己起不了自己）
// #output: outer: inner ended with 5
import std.io;
import std.io.process;
import std.core.mem;
import std.core.time;
import std.core.collections.{List};

fn inner() !void {
    const stop = process.catch_stop();
    var buf: [64]u8 = undefined;
    var line: [64]u8 = undefined;
    var input = io.BufferedReader.init(io.stdin(), &buf);
    const got = (try input.read_line(&line)) ?? "nothing";
    io.println($"got <{got.trim()}>");
    io.stdout().flush() catch {};
    if (stop.wait_timeout(time.Duration.from_secs(30))) process.exit(5);
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    const fs = io.blocking();
    const exe = (try process.exe_path(a)).!;
    defer mem.free(a, exe);
    if (args.list.len > 1 and args.list[1] == "inner") return inner();
    if (args.list.len > 1) {
        io.println($"outer: inner ended with {try process.run_foreground(fs, .{ .argv = &.{ exe, "inner" } })}");
        return;
    }
    var c = try process.spawn(fs, .{ .argv = &.{ exe, "outer" }, .terminal = .{ .cols = 80, .rows = 25 } });
    const screen = c.stdout.!;
    var seen = List(u8).init(a);
    defer seen.deinit();
    try c.stdin.!.write_all(fs, "hello\r");
    var buf: [1024]u8 = undefined;
    var pressed = false;
    while (true) {
        const n = try screen.read(fs, &buf);
        if (n == 0) break;
        seen.append_slice(buf[0..n]);
        if (!pressed and seen.items.contains("got <hello>")) {
            pressed = true;
            try c.stdin.!.write_all(fs, "\x03");
        }
    }
    fs.close(screen);
    _ = c.wait(fs);
    const at = seen.items.index_of("outer: ") ?? return error.no_outer;
    const end = seen.items[at..].index_of("5") ?? return error.wrong_code;
    io.println(seen.items[at .. at + end + 1]);
}
