// 接住“请停下”（process.catch_stop，std.md 第 3.3 节）：起在伪终端里，按一下 Ctrl+C 它自己收尾、退出码是它给的；
// 收尾卡住了，再按一下马上结束；没接的按一下就结束。自己起自己：参数是子进程要做的那一种
// #not: wasm32, runner（wasm 没有子进程、没有信号；模拟器里自己起不了自己）
// #output: 收尾: bye 7
// #output: 卡住: stuck 按两下才停
// #output: 没接: 直接停
import std.io;
import std.io.process;
import std.core.mem;
import std.core.time;
import std.core.collections.{List};
import std.thread;

fn child(kind: []const u8) void {
    if (kind == "plain") {
        io.println("ready");
        thread.sleep(time.Duration.from_secs(60));
        return;
    }
    const stop = process.catch_stop();
    if (stop.is_set() or process.catch_stop() != stop) return;
    io.println("ready");
    if (!stop.wait_timeout(time.Duration.from_secs(60))) return;
    io.println(if (kind == "tidy") "bye" else "stuck");
    io.stdout().flush() catch {};
    if (kind != "tidy") thread.sleep(time.Duration.from_secs(60));
    process.exit(7);
}

fn read_until(f: io.File, seen: *List(u8), want: []const u8) !bool {
    var buf: [1024]u8 = undefined;
    while (!seen.items.contains(want)) {
        const n = try f.read(io.blocking(), &buf);
        if (n == 0) return false;
        seen.append_slice(buf[0..n]);
    }
    return true;
}

// 起一个，等它说 ready，按 Ctrl+C；words 里的每一个字出来以后再按一次
fn press(a: mem.Allocator, kind: []const u8, words: []const []const u8) !u32 {
    const fs = io.blocking();
    const exe = (try process.exe_path(a)).!;
    defer mem.free(a, exe);
    var c = try process.spawn(fs, .{ .argv = &.{ exe, kind }, .terminal = .{ .cols = 80, .rows = 25 } });
    var seen = List(u8).init(a);
    defer seen.deinit();
    const screen = c.stdout.!;
    if (!(try read_until(screen, &seen, "ready"))) return error.no_ready;
    try c.stdin.!.write_all(fs, "\x03");
    for w in words {
        if (!(try read_until(screen, &seen, w))) return error.no_answer;
        if (w != "bye") try c.stdin.!.write_all(fs, "\x03");
    }
    _ = try read_until(screen, &seen, "不会有的字");
    fs.close(screen);
    return c.wait(fs);
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) return child(args.list[1]);
    io.println($"收尾: bye {try press(a, "tidy", &.{"bye"})}");
    const stuck = try press(a, "stuck", &.{"stuck"});
    io.println($"卡住: {if (stuck != 7 and stuck != 0) "stuck 按两下才停" else "自己退的"}");
    const plain = try press(a, "plain", &.{});
    io.println(if (plain != 0) "没接: 直接停" else "没接: 没停");
}
