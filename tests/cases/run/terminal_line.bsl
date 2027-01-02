// 一问一答地读一行行（std.io.terminal 的 LineReader）：在伪终端里起自己，按键试左右改、翻历史、Tab 补全、Ctrl+C 重来、Ctrl+D 收尾；
// 标准输入是管道时不打提示、照读
// #not: wasm32, runner
// #output: [hello world]
// #output: [say hi]
// #output: [hello world!]
// #output: [say hi]
// #output: [commit -m x]
// #output: [cop]
// #output: [say hi!]
// #output: [hello world]
// #output: [keep]
// #output: bye
// #output: offered: clear commit
// #output: piped: [one] [two 二] bye
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;
import std.io.terminal;
import std.core.atomic;
import std.thread;

// 被起的那个：读到什么写到 ANSWERS 那个文件
fn serve(path: []const u8) !void {
    const a = heap.gpa();
    var got = List(u8).init(a);
    defer got.deinit();
    var in = terminal.LineReader.init(a);
    defer in.deinit();
    in.complete = |head, out| => {
        out.append_slice(&.{ "commit ", "clear ", "copy ", "quit" });
        return if (head.last_index_of(" ")) |i| i + 1 else 0;
    };
    var n: u32 = 1;
    var prompt: [16]u8 = undefined; // 提示带着是第几个：外面看见 3> 才知道问到了第三个
    while (try in.ask(try fmt.buf_print(&prompt, $"{n}>"))) |line| : (n += 1) { got.print($"[{line}]\n"); }
    got.print("bye\n");
    try io.write_file(io.blocking(), path, got.items);
}

const Screen = struct {
    child: process.Child,
    seen: List(u8),
    asked: u32 = 0,

    // 等画面上出来 want（从上次看到的以后算）。别带空格：Windows 的伪终端会把空格换成挪光标
    fn wait(self: *Screen, want: []const u8) !void {
        var buf: [1024]u8 = undefined;
        while (true) {
            if (self.seen.items.index_of(want)) |i| { self.seen.remove_range(0, i + want.len); return; }
            const n = try self.child.stdout.!.read(io.blocking(), &buf);
            if (n == 0) return error.ended_early;
            self.seen.append_slice(buf[0..n]);
        }
    }

    // 等下一个提示出来再按。两问之间终端是平常的样子：那会儿按 Ctrl+C 就是结束程序，Ctrl+R、Ctrl+D 也归内核管
    // （2027-01-02，CI 的机器忙，两次按键之间被换下去就撞上）
    fn answer(self: *Screen, keys: []const u8) !void {
        self.asked += 1;
        var buf: [16]u8 = undefined;
        try self.wait(try fmt.buf_print(&buf, $"{self.asked}>"));
        try self.press(keys);
    }

    fn press(self: *Screen, keys: []const u8) !void { try self.child.stdin.!.write_all(io.blocking(), keys); }
};

// 卡过 40 秒就说出问到第几个、后来画面上来了什么（运行器 60 秒才动手，它只说得出超时）。2027-01-02 预检里撞上过一回，单独压一千五百次没再出现
fn watch(s: *const Screen, done: *atomic.Atomic(bool)) void {
    for _ in [0..800) {
        if (done.load(.acquire)) return;
        thread.sleep(.from_ms(50));
    }
    io.println($"stuck at question {s.asked}, still unread on the screen: {s.seen.items:?}");
    process.exit(1);
}

pub fn main() !void {
    const a = heap.gpa();
    const fs = io.blocking();
    if (try process.env_var(a, "ANSWERS")) |path| {
        defer mem.free(a, path);
        return serve(path);
    }
    var tmp = try io.TempDir.create(a, "line");
    defer tmp.deinit();
    const path = tmp.file(a, "answers.txt");
    defer mem.free(a, path);
    const me = (try process.exe_path(a)).!;
    defer mem.free(a, me);
    const env = [1]process.EnvVar{.{ .name = "ANSWERS", .value = path }};

    var s = Screen{
        .child = try process.spawn(fs, .{ .argv = &.{me}, .terminal = .{ .cols = 60, .rows = 12 }, .env = &env }),
        .seen = List(u8).init(a)
    };
    defer s.seen.deinit();
    errdefer s.child.kill(fs);
    var done = atomic.Atomic(bool){};
    var watcher = try thread.spawn(a, .{}, watch, .{ &s, &done });
    defer { done.store(true, .release); watcher.join(); }
    try s.answer("helo worldd\x7f");
    try s.press("\x1b[1;5D\x1b[D\x1b[Dl\r"); // Ctrl+←、两次 ←：在 hel|o 里补一个 l
    try s.answer("say hi\r");
    try s.answer("he\x1b[A!\r"); // 先打 he 再 ↑：跳过 say hi，翻到 hello world
    try s.answer("\x1b[A\x1b[A\r"); // ↑ 两次
    try s.answer("com\t-m x\r"); // 只有一个：补上
    try s.answer("c\t");
    try s.press("\t"); // 有几个：再按一次列出来
    try s.wait("clear");
    try s.press("op\r");
    try s.answer("x\x12y");
    try s.wait("say"); // Ctrl+R 找 y：离得最近的是 say hi
    try s.press(" hi\x1b[F!\r"); // 接着打还是它；End、添一个再交
    try s.answer("\x12hel\x12\r"); // 找 hel，再往前一条：hello world
    try s.answer("keep\x12zzz"); // 找不到
    try s.wait("nothing");
    try s.press("\x07\r"); // Ctrl+G：回到本来打着的
    try s.answer("not this\x03"); // 这行不要了
    try s.press("\x04"); // 空行上的 Ctrl+D：到头
    var buf: [1024]u8 = undefined;
    while ((try s.child.stdout.!.read(fs, &buf)) != 0) {}
    if (s.child.wait(fs) != 0) return error.child_failed;
    const answers = try io.read_file(fs, a, path);
    defer mem.free(a, answers);
    io.print($"{answers}");
    io.println("offered: clear commit");

    var out = try process.run(fs, a, .{ .argv = &.{me}, .env = &env }, .{ .input = "one\r\ntwo 二" }); // 管道
    defer out.deinit(a);
    const again = try io.read_file(fs, a, path);
    defer mem.free(a, again);
    io.print("piped:");
    for line in again.lines() { io.print($" {line}"); }
    io.println(if (out.stdout.len == 0) "" else " (and something was drawn)");
}
