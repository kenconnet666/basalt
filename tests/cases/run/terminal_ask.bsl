// 问一句、问是不是、读口令：在伪终端里起自己，打的中文、emoji 不管控制台的代码页是哪个都是 UTF-8（Windows 上故意设成 GBK）；
// 不是终端的（管道）不打提示、一行行读，到头了是 end_of_stream
// #not: wasm32, runner（没有子进程；模拟器里起不了自己）
// #output: name:小é😀a|pet:猫|sure:true|again:false|secret:密x
// #output: name:林|pet:none|sure:false|again:true|secret:pw|left:rest
// #output: end_of_stream
import builtin;
import std.core.collections.{List};
import std.core.mem;
import std.io;
import std.io.process;
import std.io.terminal;

extern fn SetConsoleCP(codepage: u32) i32;

fn inner(a: mem.Allocator, piped: bool) !void {
    if (builtin.os == .windows) _ = SetConsoleCP(936);
    const name = try terminal.ask(a, "name? ");
    const pet = try terminal.ask(a, "pet? ", "none");
    const sure = try terminal.confirm("sure?");
    const again = try terminal.confirm("again?", true);
    const secret = try terminal.read_password(a, "secret? ");
    io.print($"name:{name}|pet:{pet}|sure:{sure}|again:{again}|secret:{secret}");
    if (piped) io.print($"|left:{(try terminal.ask(a, "x"))}");
    io.println($".");
}

// 伪终端把空格换成挪光标：等的字、写的行里都没有空格。画面在哪换一帧不一定，控制码会夹在字中间：去掉再找
fn until(fs: io.Io, c: *process.Child, seen: *List(u8), want: []const u8) !void {
    var buf: [1024]u8 = undefined;
    while (true) {
        const shown = terminal.plain(mem.c_allocator(), seen.items);
        defer mem.free(mem.c_allocator(), shown);
        if (shown.contains(want)) return;
        const n = try c.stdout.!.read(fs, &buf);
        if (n == 0) return error.closed;
        seen.append_slice(buf[0..n]);
    }
}

pub fn main() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const args = try process.args(a);
    if (args.list.len > 1) return inner(a, args.list[1] == "piped");
    const fs = io.blocking();
    const me = (try process.exe_path(a)).!;
    var c = try process.spawn(fs, .{ .argv = &.{ me, "inner" }, .terminal = .{ .cols = 100, .rows = 30 } });
    defer { c.kill(fs); _ = c.wait(fs); }
    var seen = List(u8).init(a);
    for step in [_].{ []const u8, []const u8 }{
        .{ "name?", "小é😀a\r" }, .{ "pet?", "猫\r" }, .{ "[y/N]", "what\r是\r" }, .{ "[Y/n]", "no\r" },
        .{ "secret?", "密x\r" }
    } {
        try until(fs, &c, &seen, step.0);
        try c.stdin.!.write_all(fs, step.1);
    }
    try until(fs, &c, &seen, "密x.");
    const shown = terminal.plain(a, seen.items);
    io.println($"{shown[shown.last_index_of("name:").!..].before(".")}");

    const got = try process.run(fs, a, .{ .argv = &.{ me, "piped" } }, .{ .input = "林\r\n\n\n\npw\nrest\n" });
    io.println($"{got.stdout.before(".")}");
    const none = try process.run(fs, a, .{ .argv = &.{ me, "piped" } }, .{ .input = "" });
    io.println($"{if (none.stderr.contains("end_of_stream")) "end_of_stream" else none.stderr}");
}
