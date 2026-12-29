// run_with 的 input：一大段从标准输入交给子进程、边写边读（比管道的缓冲大得多也不会互相卡住）；子进程不读就走了照常；阻塞版和事件版都行
// #test
// #output: 2 passed, 0 failed
// #not: wasm32（子进程）
import builtin;
import std.io;
import std.core.mem;
import std.core.testing;
import std.core.collections.List;

const windows = builtin.os == .windows;

fn exercise(fs: io.Io, a: mem.Allocator) !void {
    var text: List(u8) = .init(a);
    defer text.deinit();
    for i in [0..20_000) { text.print($"line {i}\n"); }
    const cat: []const []const u8 = if (windows) &.{ "findstr", "^" } else &.{"cat"};
    var out = try io.process.run_with(fs, a, .{ .argv = cat }, .{ .input = text.items });
    defer out.deinit(a);
    try #expect(out.code == 0);
    var n: usize = 0;
    var lines = out.stdout.lines();
    while (lines.next()) |l| {
        try #expect(l.starts_with("line "));
        n += 1;
    }
    try #expect(n == 20_000);

    const leaves: []const []const u8 = if (windows) &.{ "cmd.exe", "/c", "exit 3" } else &.{ "sh", "-c", "exit 3" };
    var gone = try io.process.run_with(fs, a, .{ .argv = leaves }, .{ .input = text.items });
    defer gone.deinit(a);
    try #expect(gone.code == 3);
}

test "阻塞版" { try exercise(io.blocking(), testing.allocator()); }

fn inside(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a) catch { failed.* = true; };
}

test "事件版" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    var failed = false;
    ev.run(inside, .{ &ev, a, &failed });
    try #expect(!failed);
}
