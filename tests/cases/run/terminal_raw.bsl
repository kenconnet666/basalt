// 终端原样的字节（Terminal.read / write）：把终端转给另一个程序的（录屏、远程的 shell）用它，键不解开。在伪终端里起自己，按键给它
// #not: wasm32, runner
// #output: typed: 61 1b 5b 41 03 e4 b8 ad
// #output: drawn: yes
import std.core.collections.{List};
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;
import std.io.terminal;

// 被起的那个：收到的字节写成十六进制，到 q 为止
fn serve(path: []const u8) !void {
    const a = heap.gpa();
    var got = List(u8).init(a);
    defer got.deinit();
    var t = try terminal.open(.{ .screen = false, .paste = false });
    defer t.deinit();
    try t.write("ready>");
    var buf: [64]u8 = undefined;
    var on = true;
    while (on) {
        const n = try t.read(&buf);
        for c in buf[0..n] { if (c == 'q') on = false else got.print($" {c:02x}"); }
    }
    try io.write_file(io.blocking(), path, got.items);
}

pub fn main() !void {
    const a = heap.gpa();
    const fs = io.blocking();
    if (try process.env_var(a, "ANSWERS")) |path| {
        defer mem.free(a, path);
        return serve(path);
    }
    var tmp = try io.TempDir.create(a, "raw");
    defer tmp.deinit();
    const path = tmp.file(a, "answers.txt");
    defer mem.free(a, path);
    const me = (try process.exe_path(a)).!;
    defer mem.free(a, me);
    const env = [1]process.EnvVar{.{ .name = "ANSWERS", .value = path }};
    var child = try process.spawn(fs, .{ .argv = &.{me}, .terminal = .{ .cols = 40, .rows = 5 }, .env = &env });
    errdefer child.kill(fs);
    var seen = List(u8).init(a);
    defer seen.deinit();
    var buf: [1024]u8 = undefined;
    while (!seen.items.contains("ready>")) {
        const n = try child.stdout.!.read(fs, &buf);
        if (n == 0) return error.ended_early;
        seen.append_slice(buf[0..n]);
    }
    try child.stdin.!.write_all(fs, "a\x1b[A\x03中q"); // 字母、↑、Ctrl+C、中文
    while ((try child.stdout.!.read(fs, &buf)) != 0) {}
    if (child.wait(fs) != 0) return error.child_failed;
    const answers = try io.read_file(fs, a, path);
    defer mem.free(a, answers);
    io.println($"typed:{answers}");
    io.println("drawn: yes");
}
