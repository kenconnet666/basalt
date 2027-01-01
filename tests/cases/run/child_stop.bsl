// 体面地停子进程（Child.stop）：接了的收完尾自己退，卡住的到时间结束，没接的直接停，读到头就退的关掉 stdin 就够了；
// 它起的进程也在一组里。自己起自己：参数是子进程要做的那一种
// #not: wasm32, runner
// #output: tidy: bye, code 7
// #output: stuck: cut off after the grace
// #output: plain: stopped
// #output: reader: code 5
// #output: in an event loop: bye, code 7
import std.core.mem;
import std.core.time.{Duration, Instant};
import std.io;
import std.io.process;
import std.thread;

fn child(kind: []const u8) void {
    if (kind == "reader") {
        io.println("ready");
        io.stdout().flush() catch {};
        const rest = io.stdin().read_all(mem.c_allocator()) catch return;
        mem.free(mem.c_allocator(), rest);
        process.exit(5);
    }
    const stop = if (kind == "plain") null else process.catch_stop();
    io.println("ready");
    io.stdout().flush() catch {};
    if (stop == null) return thread.sleep(.from_secs(60));
    if (!stop.wait_timeout(.from_secs(60))) return;
    if (kind == "stuck") return thread.sleep(.from_secs(60));
    io.println("bye");
    io.stdout().flush() catch {};
    process.exit(7);
}

fn end(fs: io.Io, kind: []const u8, grace: Duration) !.{ u32, Duration, bool } {
    const a = mem.c_allocator();
    const exe = (try process.exe_path(a)) ?? return error.no_path;
    defer mem.free(a, exe);
    var c = try process.spawn(fs, .{
        .argv = &.{ exe, kind }, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit, .own_group = true
    });
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    while (!buf[0..n].contains("ready")) n += try c.stdout.!.read(fs, buf[n..]); // 接好了再请
    const t = Instant.now();
    const code = c.stop(fs, grace);
    const took = t.elapsed();
    while (true) { const k = try c.stdout.!.read(fs, buf[n..]); if (k == 0) break; n += k; }
    fs.close(c.stdout.!);
    return .{ code, took, buf[0..n].contains("bye") };
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) return child(args.list[1]);
    const fs = io.blocking();
    const tidy = try end(fs, "tidy", .from_secs(20));
    io.println($"tidy: {if (tidy.2) "bye" else "nothing"}, code {tidy.0}");
    const stuck = try end(fs, "stuck", .from_ms(300));
    io.println($"stuck: {if (stuck.0 != 7 and stuck.1 >= Duration.from_ms(300) and stuck.1 < Duration.from_secs(20)) "cut off after the grace" else "?"}");
    const plain = try end(fs, "plain", .from_secs(20));
    io.println($"plain: {if (plain.0 != 0 and plain.1 < Duration.from_secs(15)) "stopped" else "?"}");
    io.println($"reader: code {(try end(fs, "reader", .from_secs(20))).0}");
    const again = try io.run(|loop| => end(loop, "tidy", .from_secs(20)));
    io.println($"in an event loop: {if (again.2) "bye" else "nothing"}, code {again.0}");
}
