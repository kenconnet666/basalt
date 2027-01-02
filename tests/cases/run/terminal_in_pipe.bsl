// 夹在管道中间也能开整屏（terminal.open(.{ .tty = true })）：标准输入收东西，人在屏幕上按键，挑中的写到标准输出。不写 .tty 照旧是
// not_a_terminal——prog > 文件 时不该占人家的屏幕（2027-01-02：ls | pick | xargs rm 这种以前写不了）
// #not: wasm32, runner
// #output: drawn on the terminal: true
// #output: in the file: apple z 61x9 true
import builtin;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;
import std.io.terminal;

// 被起的那个：收一行，等一个键，把两样写到标准输出
fn pick() !void {
    var buf: [256]u8 = undefined;
    var in = io.BufferedReader.init(io.stdin(), &buf);
    var line: [64]u8 = undefined;
    const got = (try in.take_line()) ?? "nothing";
    const n = #min(got.len, line.len);
    mem.copy(&line, got[0..n]);
    var refused = false;
    if (terminal.open(.{})) |x| { var y = x; y.deinit(); } else |e| refused = e == error.not_a_terminal;
    var t = try terminal.open(.{ .tty = true });
    t.page.print(0, 0, .{}, $"which one? {line[0..n]}");
    try t.show();
    var key: u21 = '?';
    while (try t.next(.from_secs(20))) |e| { if (e is .key k) if (k.code is .char c) { key = c; break; }; }
    const size = terminal.Size{ .columns = t.page.columns, .rows = t.page.rows };
    t.deinit();
    io.println($"{line[0..n]} {key:c} {size.columns}x{size.rows} {refused}");
}

pub fn main() !void {
    const a = heap.gpa();
    const fs = io.blocking();
    if (try process.env_var(a, "PICK_ME")) |x| {
        mem.free(a, x);
        return pick();
    }
    var tmp = try io.TempDir.create(a, "pipe");
    defer tmp.deinit();
    const out = tmp.file(a, "out.txt");
    defer mem.free(a, out);
    const me = (try process.exe_path(a)).!;
    defer mem.free(a, me);
    const line = fmt.alloc_print(a, if (builtin.os == .windows) $"echo apple| \"{me}\" > \"{out}\"" else $"echo apple | '{me}' > '{out}'");
    defer mem.free(a, line);
    var child = try process.spawn(fs, .{
        ..process.shell(line), .terminal = .{ .cols = 61, .rows = 9 }, .env = &.{ .{ .name = "PICK_ME", .value = "1" } }
    });
    var seen = List(u8).init(a);
    defer seen.deinit();
    var buf: [1024]u8 = undefined;
    while (!seen.items.contains("apple")) {
        const n = try child.stdout.!.read(fs, &buf);
        if (n == 0) break;
        seen.append_slice(buf[0..n]);
    }
    try child.stdin.!.write_all(fs, "z");
    while ((try child.stdout.!.read(fs, &buf)) != 0) {}
    const code = child.wait(fs);
    if (code != 0) io.println($"exit {code}: {terminal.plain(a, seen.items)}");
    const text = try io.read_file(fs, a, out);
    defer mem.free(a, text);
    io.println($"drawn on the terminal: {seen.items.contains("which one?")}");
    io.println($"in the file: {text.trim()}");
}
