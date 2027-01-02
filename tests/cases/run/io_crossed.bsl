// 一样东西在一种 Io 里建、换另一种用：事件循环 ↔ 阻塞的、一个循环 → 另一个线程上的循环；文件（顺序、按位置、追加）、子进程的管道、
// 套接字，读写和关都换着来。Linux 上一直行；Windows 上循环建的是 overlapped 的、接在它的完成端口上（2027-01-02 以前：顺序读写失败；
// read_at 当成没成就返回了，数据随后写进不归它的内存、通知把循环搞崩；套接字在别处关了，号给了新开的监听，accept 永远等）
// #not: wasm32, runner
// #output: loop then plain: first second third fourth | second | first | 27
// #output: plain then loop: first second third fourth | second | first | 27
// #output: loop then loop: first second third fourth | second | first | 27
// #output: loop then plain: hi 0 hey hey
// #output: plain then loop: hi 0 hey hey
// #output: loop then loop: hi 0 hey hey
import std.core.mem;
import std.diag;
import std.io;
import std.io.process;
import std.thread;

// 都在 one 里建好
const Things = struct {
    path: []const u8,
    w: io.File,
    more: io.File, // 追加的
    r: io.File,
    child: process.Child,
    l: io.TcpListener,
    near: io.TcpStream,

    fn open(one: io.Io, path: []const u8) !Things {
        const w = try one.create(path);
        errdefer w.close(one);
        try w.write_all(one, "first\n");
        const more = try one.open(path, .{ .append = true });
        errdefer more.close(one);
        const r = try one.open(path, .{});
        errdefer r.close(one);
        const l = try io.TcpListener.listen(one, .localhost(0));
        errdefer l.close(one);
        const near = try io.TcpStream.connect(one, .localhost(try l.port()));
        errdefer near.close(one);
        const child = try process.spawn(one, .{ ..process.shell("echo hi"), .stdout = .pipe, .stderr = .ignore });
        return .{ .path, .w, .more, .r, .child, .l, .near };
    }

    // 在 two 里用、在 two 里关；说的话交回去
    fn use(self: *Things, two: io.Io, @arena a: mem.Allocator, name: []const u8) !void {
        defer {
            for f in [_]io.File{ self.w, self.more, self.r, self.child.stdout.! } { f.close(two); }
            self.l.close(two);
            self.near.close(two);
        }
        var six: [6]u8 = undefined;
        var seven: [7]u8 = undefined;
        try self.r.read_exact(two, &six);
        try self.w.write_all(two, "second\n");
        try self.more.write_all(two, "third\n");
        try self.more.write_all(two, "fourth\n");
        try self.r.read_exact(two, &seven);
        if (try self.r.read_at(two, &six, 0) != 6) return error.short;
        const whole = (try io.read_file(two, a, self.path)).replace(a, "\n", " ");
        io.println($"{name}: {whole.trim()} | {seven[0..].trim()} | {six[0..].trim()} | {try self.w.len(two) + 1}");
        var b: [2]u8 = undefined;
        try self.child.stdout.!.read_exact(two, &b);
        const code = self.child.wait(two);
        const far = try self.l.accept(two);
        defer far.close(two);
        var c: [3]u8 = undefined;
        var d: [3]u8 = undefined;
        try self.near.write_all(two, "hey");
        try far.read_exact(two, &c);
        try far.write_all(two, &c);
        try self.near.read_exact(two, &d);
        (&said as io.Writer).print($"{name}: {b[0..]} {code} {c[0..]} {d[0..]}\n") catch {};
    }
};

var said_room: [400]u8 = undefined;
var said: io.FixedWriter = .{ .buf = &.{} };

fn both(one: io.Io, two: io.Io, @arena a: mem.Allocator, dir: *io.TempDir, name: []const u8) !void {
    for k in [0 as u32..3) { // 关掉以后，号多半给了下一轮新开的
        var t = try Things.open(one, dir.file(a, name));
        if (k == 2) { try t.use(two, a, name); continue; }
        for f in [_]io.File{ t.w, t.more, t.r, t.child.stdout.! } { f.close(two); }
        t.l.close(two);
        t.near.close(two);
        _ = t.child.wait(two);
    }
}

pub fn main() !void {
    said.buf = &said_room;
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try io.TempDir.create(a, "crossed");
    defer dir.deinit();
    try io.run(|fs| => {
        const plain = io.blocking();
        try both(fs, plain, a, &dir, "loop then plain");
        try both(plain, fs, a, &dir, "plain then loop");
        var t = try Things.open(fs, dir.file(a, "loop then loop"));
        var over: u32 = 0;
        var other = try thread.spawn(mem.c_allocator(), .{}, |x: *Things, al: mem.Allocator, flag: *u32| => {
            io.run(|two| => x.use(two, al, "loop then loop")) catch |e| io.println($"another loop: {diag.why(e)}");
            #atomic_store(flag, 1, .release);
        }, .{ &t, a, &over });
        defer other.deinit();
        while (#atomic_load(&over, .acquire) == 0) try fs.sleep(.from_ms(5)); // 这边的循环照转：通知要是投错了地方就看得见
    });
    io.print(said.buf[0..said.len]);
}
