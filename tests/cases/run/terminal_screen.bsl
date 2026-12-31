// std.io.terminal：在伪终端里起自己，按键、粘贴、换大小都收得到，画面只写变了的；panic 时先还原终端再说话
// #not: wasm32, runner（没有子进程；模拟器里起不了自己）
// #output: size 60x12
// #output: up ctrl+c alt+x 中 enter escape
// #output: pasted [ab-cd]
// #output: resized 50x10
// #output: panic after the screen is put back, exit 101
import builtin;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.time;
import std.io;
import std.io.process;
import std.io.terminal;
import std.thread;

fn note(path: []const u8, s: fmt.Interp) !void {
    const fs = io.blocking();
    var f = try fs.open(path, .{ .write = true, .create = true, .append = true });
    defer f.close(fs);
    try f.write_all(fs, fmt.alloc_print(mem.c_allocator(), s));
}

// 控制台里压着几个没读的输入：卡住时分得清是按键没到，还是到了没醒
fn pending() i64 {
    if (builtin.os != .windows) return -1;
    var n: u32 = 0;
    return if (GetNumberOfConsoleInputEvents(GetStdHandle(0xfffffff6), &n) != 0) n else -1;
}

extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn GetNumberOfConsoleInputEvents(h: ?*anyopaque, n: *u32) i32;

// 里头的那个：收到什么就在下一行写什么（不写空格：Windows 的伪终端把空格换成挪光标）
fn inner() !void {
    var t = try terminal.open(.{});
    defer t.deinit();
    var line: i32 = 1;
    t.page.print(0, 0, .{ .bold = true }, $"size={t.page.columns}x{t.page.rows}.");
    try t.show();
    const heard = try process.env_var(mem.c_allocator(), "SCREEN_HEARD"); // 收到的每一样记一行，卡住时外面的打出来
    var quiet: u32 = 0;
    while (true) {
        const e = try t.next(time.Duration.from_secs(5)) ?? {
            quiet += 1;
            if (heard) |path| try note(path, $"nothing for 5 s, {pending()} input records waiting\n");
            if (quiet == 12) return error.nothing_came;
            continue;
        };
        quiet = 0;
        if (heard) |path| try note(path, $"{e:?}\n");
        const names = .{ "up", "ctrl+c", "alt+x", "enter", "escape" };
        switch (e) {
            .key => |k| {
                if (k.is("p")) #panic("boom");
                for n in names { if (k.is(n)) t.page.print(0, line, .{}, $"key={n}."); }
                if (k.is("中")) t.page.print(0, line, .{ .fg = .red }, "key=中.");
            },
            .paste => |s| t.page.print(0, line, .{}, $"pasted=[{s}]."),
            .resize => |s| { line = 1; t.page.print(0, line, .{}, $"resized={s.columns}x{s.rows}."); },
            .mouse => {},
        }
        line += 1;
        try t.show();
    }
}

const Eyes = struct {
    fs: io.Io,
    c: *process.Child,
    seen: List(u8),
    heard: []const u8,

    // 发 keys，等到 want 画出来
    fn send(self: *Eyes, keys: []const u8, want: []const u8) !void {
        self.seen.clear();
        if (keys.len != 0) try self.c.stdin.!.write_all(self.fs, keys);
        try self.wait(want);
    }

    fn wait(self: *Eyes, want: []const u8) !void {
        var buf: [1024]u8 = undefined;
        while (!shows(self.seen.items, want)) {
            const n = try self.c.stdout.!.read(self.fs, &buf);
            if (n == 0) {
                io.eprintln($"ended before '{want}' was drawn; what came: {self.seen.items:?}");
                return error.ended_early;
            }
            self.seen.append_slice(buf[0..n]);
        }
    }
};

// 画出来的字里有没有 want。转义序列、空格、换行不算：机器忙的时候伪终端把一段字分成两截画，中间挪了光标、补了一片空格
fn shows(seen: []const u8, want: []const u8) bool {
    var plain = List(u8).init(mem.c_allocator());
    defer plain.deinit();
    var i: usize = 0;
    while (i < seen.len) : (i += 1) {
        if (seen[i] != 0x1b) {
            if (seen[i] > ' ') plain.push(seen[i]);
            continue;
        }
        if (i + 1 >= seen.len) break;
        const title = seen[i + 1] == ']'; // ESC ] … BEL
        i += 2;
        while (i < seen.len and (if (title) seen[i] != 0x07 else seen[i] < 0x40 or seen[i] > 0x7e or seen[i] == '[')) i += 1;
    }
    return plain.items.contains(want);
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) return inner();
    const fs = io.blocking();
    var tmp = try io.TempDir.create(a, "terminal-screen");
    defer tmp.deinit();
    const heard = io.path.join(a, tmp.path, "heard.txt");
    var c = try process.spawn(fs, .{
        .argv = &.{ args.list[0], "inner" }, .terminal = .{ .cols = 60, .rows = 12 },
        .env = &.{ .{ .name = "TERM", .value = "xterm-256color" }, .{ .name = "SCREEN_HEARD", .value = heard } }
    });
    var eyes = Eyes{ .fs, .c = &c, .seen = List(u8).init(a), .heard };
    defer eyes.seen.deinit();
    // 机器忙时偶尔卡在“改了大小”那一步（2026-12-30 发版时一次）：四十秒没完就把收到的原样打出来
    var watch = try thread.spawn(a, .{}, |e: *Eyes| => {
        thread.sleep(.from_secs(40));
        io.eprintln($"stuck; what came since the last step: {e.seen.items:?}");
        io.eprintln($"the program inside got: {io.read_file(io.blocking(), mem.c_allocator(), e.heard) catch "nothing"}");
        process.exit(3);
    }, .{&eyes});
    watch.detach();
    try eyes.send("", "size=60x12.");
    io.println("size 60x12");
    const pairs = [_][2][]const u8{
        .{ "\x1b[A", "up" }, .{ "\x03", "ctrl+c" }, .{ "\x1bx", "alt+x" }, .{ "中", "中" }, .{ "\r", "enter" }, .{ "\x1b", "escape" }
    };
    for p, i in pairs, [0..) {
        try eyes.send(p[0], fmt.alloc_print(a, $"key={p[1]}."));
        io.print($"{p[1]}{if (i + 1 == pairs.len) "\n" else " "}");
    }
    try eyes.send("\x1b[200~ab-cd\x1b[201~", "pasted=[ab-cd].");
    io.println("pasted [ab-cd]");
    eyes.seen.clear();
    c.resize(.{ .cols = 50, .rows = 10 });
    try eyes.wait("resized=50x10.");
    io.println("resized 50x10");
    eyes.seen.clear();
    try c.stdin.!.write_all(fs, "p");
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = c.stdout.!.read(fs, &buf) catch 0;
        if (n == 0) break;
        eyes.seen.append_slice(buf[0..n]);
    }
    const said = eyes.seen.items.index_of("panic: boom") ?? return error.no_panic;
    const back = eyes.seen.items.index_of("\x1b[?1049l") ?? return error.not_put_back;
    if (back > said) return error.too_late;
    io.println($"panic after the screen is put back, exit {c.wait(fs)}");
}
