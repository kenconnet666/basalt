// 伪终端（std.md 第 3.3 节，Command.terminal）：子进程的三个标准流都是终端、知道多大；写按键它收到、画的读得到；
// 换大小以后它看到新的；它是控制终端（Ctrl+C 打断得了）；结束以后读到结尾、退出码对；起不来的不留东西。阻塞版和事件版各跑一遍
// #not: wasm32（没有子进程）
// #test
// #output: ok   阻塞版
// #output: ok   事件版
// #output: ok   起不来的
// #output: 3 passed, 0 failed
import builtin;
import std.io;
import std.core.mem;
import std.core.testing;
import std.core.collections.{List};

// 读到 want 出现（或者读完了）；读到的都接在 seen 后面
fn read_until(fs: io.Io, f: io.File, seen: *List(u8), want: []const u8) !bool {
    var buf: [1024]u8 = undefined;
    while (!seen.items.contains(want)) {
        const n = try f.read(fs, &buf);
        if (n == 0) return false;
        seen.append_slice(buf[0..n]);
    }
    return true;
}

fn exercise(fs: io.Io, a: mem.Allocator) !void {
    var seen = List(u8).init(a);
    defer seen.deinit();
    const argv: []const []const u8 = if (builtin.os == .windows) &.{ "cmd.exe", "/q", "/k", "prompt $g" } else &.{ "sh", "-i" };
    var c = try io.process.spawn(fs, .{
        .argv, .terminal = .{ .cols = 91, .rows = 27 },
        .env = &.{ .{ .name = "PS1", .value = "> " }, .{ .name = "ENV", .value = null }, .{ .name = "TERM", .value = "xterm" } }
    });
    const keys = c.stdin.!;
    const screen = c.stdout.!;
    try #expect(c.stderr == null and c.terminal != null);
    try #expect(try read_until(fs, screen, &seen, ">"));
    // 多大：Windows 的 mode con 报列数，别的用 stty size（行 列）
    seen.items = seen.items[0..0];
    try keys.write_all(fs, if (builtin.os == .windows) "mode con\r" else "stty size\r");
    try #expect(try read_until(fs, screen, &seen, if (builtin.os == .windows) "91" else "27 91"));
    c.resize(.{ .cols = 73, .rows = 19 });
    // 换大小和按键走两条管道（Windows 的伪终端），机器忙的时候按键会抢在前面：看到的还是旧的就再问一遍
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        seen.items = seen.items[0..0];
        try keys.write_all(fs, if (builtin.os == .windows) "mode con& echo as^ked\r" else "stty size; echo as''ked\r");
        try #expect(try read_until(fs, screen, &seen, "asked"));
        if (seen.items.contains(if (builtin.os == .windows) "73" else "19 73")) break;
        try #expect(tries < 100);
        try fs.sleep(.from_ms(50));
    }
    try #expect(c.try_wait() == null);
    // 它也是子进程的控制终端：开得了 /dev/tty，Ctrl+C 打断前台的程序、回到提示符。每一句都等提示符出来再打（不然提示符插在中间）
    if (builtin.os != .windows) {
        seen.items = seen.items[0..0];
        try keys.write_all(fs, "echo ow''ned > /dev/tty\r");
        try #expect(try read_until(fs, screen, &seen, "owned\r\n> "));
        // cat 把一行抄回来了才按：shell 正在起程序的那一刻来的 Ctrl+C 会被它自己吞掉。noflsh：不然内核发完信号会清掉终端的输出，
        // shell 手快时新的提示符也在里面
        try keys.write_all(fs, "stty noflsh; cat\r");
        try keys.write_all(fs, "copied\r");
        try #expect(try read_until(fs, screen, &seen, "copied\r\ncopied"));
        seen.items = seen.items[0..0];
        try keys.write_all(fs, "\x03");
        try #expect(try read_until(fs, screen, &seen, ">")); // 新的提示符出来再打：跟在 Ctrl+C 后面的它会丢掉
        try keys.write_all(fs, "echo ba''ck\r");
        try #expect(try read_until(fs, screen, &seen, "back"));
    }
    // 结束：剩下画的读得完、读到结尾，退出码是它的
    try keys.write_all(fs, if (builtin.os == .windows) "echo la^st& exit 5\r" else "echo la''st; exit 5\r");
    seen.items = seen.items[0..0];
    try #expect(!(try read_until(fs, screen, &seen, "不会有的字")));
    try #expect(seen.items.contains("last"));
    c.resize(.{ .cols = 80, .rows = 24 }); // 已经结束了：什么也不做
    fs.close(screen);
    try #expect(c.wait(fs) == 5 and c.terminal == null);
}

test "阻塞版" {
    try exercise(io.blocking(), testing.allocator());
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a) catch |e| {
        io.eprint($"error: {e}");
        failed.* = true;
    };
}

test "事件版" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    try #expect(!failed);
}

test "起不来的" {
    // QEMU 的用户态模拟把 vfork 当 fork 做：子进程里 exec 失败的错误码传不回来，看到的是起来了、127 退出（交叉的几个平台在 CI 上这么跑）
    if (io.process.spawn(io.blocking(), .{ .argv = &.{"no-such-program-basalt-test"}, .terminal = .{} })) |started| {
        var c = started;
        io.blocking().close(c.stdout.!);
        try #expect(c.wait(io.blocking()) == 127);
    } else |e| {
        try #expect(e == error.not_found);
    }
}
