// 进度条
import std.core.fmt;
import std.core.io;
import std.core.text;
import std.core.time.{Duration, Instant};
import ..index as out;
import .index.{size};

/// 做到哪了，写在标准错误的最后一行（标准输出照样能接管道）；不是终端的（重定向到日志、CI）一个字不写：
///     var p = terminal.Progress.init("reading pay.csv", .{ .total = size, .bytes = true });
///     defer p.deinit();                 // 擦掉
///     … p.add(n);                       // 哪个线程都行，随便多勤：一秒最多画十次
/// 打出来是：reading pay.csv  42% ━━━━━━━━──────────  132.0 MiB of 312.4 MiB, 58.1 MiB/s, 3s left
@also_called("ProgressBar", "tqdm", "progress_bar", "indicatif", "Spinner")
pub const Progress = struct {
    label: []const u8,
    o: Options,
    on: bool,
    start: Instant,
    @align(8) seen: u64 = 0, // 做了多少
    @align(8) due: u64 = 0, // 到这个时刻（离开始几纳秒）再画
    wide: usize = 0, // 上次画了几列：擦的时候照它
    busy: u32 = 0, // 有线程正在画

    pub const Options = struct {
        total: u64 = 0, // 一共多少；0 是不知道：只写做了多少、多快
        bytes: bool = false, // 数的是字节：写成 132.0 MiB
        show: ?bool = null, // null 是看标准错误接的是不是终端
    };

    pub fn init(label: []const u8, o: Options = .{}) Progress {
        return .{ .label, .o, .on = o.show ?? out.is_terminal(.stderr), .start = .now() };
    }

    /// 又做了 n 个
    pub fn add(self: *Progress, n: u64 = 1) void {
        _ = #atomic_rmw(&self.seen, .add, n, .relaxed);
        if (self.on) self.maybe();
    }

    /// 一共做了 n 个
    pub fn set(self: *Progress, n: u64) void {
        #atomic_store(&self.seen, n, .relaxed);
        if (self.on) self.maybe();
    }

    /// 在进度条上面打一行：$"skipped {name}"（直接 io.println 会和进度条写在一行上）
    pub fn note(self: *Progress, s: fmt.Interp) void {
        while (#atomic_cmpxchg(&self.busy, 0, 1, .acquire, .relaxed) != null) {}
        defer #atomic_store(&self.busy, 0, .release);
        self.wipe();
        #atomic_store(&self.due, 0, .relaxed);
        out.eprintln(s);
    }

    /// 擦掉这一行：后面打的字从头写起
    pub fn deinit(self: *Progress) void {
        while (#atomic_cmpxchg(&self.busy, 0, 1, .acquire, .relaxed) != null) {}
        self.wipe();
        self.on = false;
        #atomic_store(&self.busy, 0, .release);
    }

    fn maybe(self: *Progress) void {
        const now = self.start.elapsed().ns;
        if (now < #atomic_load(&self.due, .relaxed) or #atomic_cmpxchg(&self.busy, 0, 1, .acquire, .relaxed) != null)
            return;
        #atomic_store(&self.due, now + 100_000_000, .relaxed);
        self.draw(now);
        #atomic_store(&self.busy, 0, .release);
    }

    fn wipe(self: *Progress) void {
        if (!self.on or self.wide == 0) return;
        var buf: [600]u8 = undefined;
        const line = fmt.buf_print(&buf, $"\r{"":<{#min(self.wide, 500)}}\r") catch return;
        out.stderr().write(line) catch {};
        self.wide = 0;
    }

    fn draw(self: *Progress, now: u64) void {
        const columns = #max(20, (if (size()) |s| s.columns else 80) as usize) - 1; // 最后一列不写：有的终端会换行
        var buf: [1024]u8 = undefined;
        var w = io.FixedWriter.init(&buf);
        self.line(&w, now, columns) catch {};
        const line = text.clip_width(w.written(), columns);
        const wide = text.width(line);
        var whole: [1600]u8 = undefined;
        const s = fmt.buf_print(&whole, $"\r{line}{"":<{self.wide -| wide}}") catch return;
        out.stderr().write(s) catch {};
        self.wide = wide;
    }

    fn line(self: *Progress, w: *io.FixedWriter, now: u64, columns: usize) !void {
        const seen = #atomic_load(&self.seen, .relaxed);
        const total = self.o.total;
        const secs = now as f64 / 1e9;
        const rate = if (secs > 0) seen as f64 / secs else 0;
        var tail_buf: [200]u8 = undefined;
        var tail = io.FixedWriter.init(&tail_buf);
        try self.amount(&tail, seen);
        if (total != 0) { try tail.write(" of "); try self.amount(&tail, total); }
        try tail.write(", ");
        try self.amount(&tail, rate as u64);
        try tail.write("/s");
        if (total > seen and rate > 0 and secs > 0.5)
            try tail.writer().print($", {Duration.from_secs(((total - seen) as f64 / rate) as u64 + 1)} left");
        try w.write(self.label);
        if (total == 0) { try w.writer().print($"  {tail.written()}"); return; }
        try w.writer().print($" {#min(seen, total) as u128 * 100 / total:>3}% ");
        const room = columns -| text.width(w.written()) -| text.width(tail.written()) -| 2;
        const n = #min(room, 30);
        if (n >= 5) {
            const full = (#min(seen, total) as u128 * n as u128 / total as u128) as usize;
            for i in [0..n) { try w.write(if (i < full) "━" else "─"); }
        }
        try w.writer().print($"  {tail.written()}");
    }

    fn amount(self: *const Progress, w: *io.FixedWriter, n: u64) !void {
        if (self.o.bytes) try w.writer().print($"{fmt.bytes(n)}") else try w.writer().print($"{n:,}");
    }
};

// ---------------------------------------------------------------- 测试

test "一行里写什么：不知道总数的、百分之几、窄的终端" {
    var buf: [1024]u8 = undefined;
    var p = Progress.init("reading", .{ .total = 200, .show = false });
    defer p.deinit();
    p.add(50);
    const at = |x: *Progress, secs: u64, columns: usize, room: []u8| => {
        var w = io.FixedWriter.init(room);
        x.line(&w, secs * 1_000_000_000, columns) catch return "?";
        return w.written() as []const u8;
    };
    try #expect(at(&p, 10, 79, &buf) == "reading  25% ━━━━━━━───────────────────────  50 of 200, 5/s, 31s left");
    try #expect(at(&p, 10, 40, &buf) == "reading  25%   50 of 200, 5/s, 31s left"); // 放不下条的只写字
    p.set(300); // 比说好的多
    try #expect(at(&p, 10, 79, &buf).starts_with("reading 100% ━━━━") and !at(&p, 10, 79, &buf).contains("left"));
    var q = Progress.init("copying", .{ .bytes = true, .show = false });
    defer q.deinit();
    q.add(3 << 20);
    try #expect(at(&q, 2, 79, &buf) == "copying  3.0 MiB, 1.5 MiB/s");
}
