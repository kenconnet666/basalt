// 两个协程等在同一样东西上，都要等得到：kqueue 里同一样东西只有一条登记，后来的把前面的盖掉（等同一个子进程的就这样卡死过，2027-01-02），别的东西、别的后端照样试一遍
// #not: wasm32, runner
// #output: accept: 2 of 2
// #output: read: 2 of 2
// #output: read and write: 2 of 2
// #output: recv_from: 2 of 2
// #output: pipe: 2 of 2
// #output: child: 2 of 2
// #output: watch: 2 of 2
import std.core.mem;
import std.core.time;
import std.diag;
import std.io;
import std.io.process;

fn pair(fs: io.Io, name: []const u8, wait: Fn(u32) !void, feed: Fn() !void) void {
    var g = io.Group.init(fs, mem.c_allocator());
    defer g.deinit();
    var came: u32 = 0;
    for k in [0 as u32..2) {
        g.spawn(|k: u32| => {
            wait(k) catch |e| { io.println($"{name} {k}: {diag.why(e)}"); return; };
            came += 1;
        }, .{k}) catch return;
    }
    fs.sleep(.from_ms(30)) catch {};
    feed() catch |e| io.println($"{name} feed: {diag.why(e)}");
    const t = time.Instant.now();
    while (came < 2 and t.elapsed() < .from_secs(20)) fs.sleep(.from_ms(5)) catch {};
    io.println($"{name}: {came} of 2");
    if (came < 2) g.cancel();
}

fn all(fs: io.Io, @arena a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, .localhost(0));
    defer l.close(fs);
    const port = try l.port();
    pair(fs, "accept", |_k| => { const s = try l.accept(fs); s.close(fs); }, || => {
        for _ in [0..2) { const s = try io.TcpStream.connect(fs, .localhost(port)); s.close(fs); }
    });
    const near = try io.TcpStream.connect(fs, .localhost(port));
    defer near.close(fs);
    const far = try l.accept(fs);
    defer far.close(fs);
    var bytes: [2]u8 = undefined;
    pair(fs, "read", |k| => { try near.read_exact(fs, bytes[k..k + 1]); }, || => far.write_all(fs, "ab"));
    pair(fs, "read and write", |k| => {
        if (k == 0) return near.read_exact(fs, bytes[0..1]);
        const big = mem.alloc(a, u8, 4 << 20);
        defer mem.free(a, big);
        big.fill(7);
        try near.write_all(fs, big);
    }, || => {
        try far.write_all(fs, "x");
        var left: usize = 4 << 20;
        var buf: [65536]u8 = undefined;
        while (left > 0) left -= try far.read(fs, &buf);
    });
    const u = try io.UdpSocket.bind(fs, .localhost(0));
    defer u.close(fs);
    const to = io.Address.localhost(try u.port());
    pair(fs, "recv_from", |_k| => { var b: [8]u8 = undefined; _ = try u.recv_from(fs, &b); }, || => {
        for _ in [0..2) { _ = try u.send_to(fs, "m", to); }
    });
    var c = try process.spawn(fs, .{ ..process.shell("echo ab&& exit 3"), .stdout = .pipe });
    pair(fs, "pipe", |_k| => { var b: [1]u8 = undefined; try c.stdout.!.read_exact(fs, &b); }, || => {});
    pair(fs, "child", |_k| => { if (c.wait(fs) != 3) return error.wrong_code; }, || => {});
    c.stdout.!.close(fs);
    var dir = try io.TempDir.create(a, "two");
    defer dir.deinit();
    pair(fs, "watch", |_k| => {
        var w = try io.Watcher.init(fs, a, dir.path, .{});
        defer w.deinit(fs);
        _ = try w.next(fs);
    }, || => io.write_file(fs, dir.file(a, "new"), "x"));
}

pub fn main() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    try io.run(|fs| => all(fs, arena.allocator()));
}
