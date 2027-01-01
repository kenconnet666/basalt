//*
压一个网址：几个连接一起问，问满多少次或者多少秒，报每秒几次、快慢的分位数、直方图、状态码、出错的几种。

    basalt run --release tools/bench/http_load.bsl -- http://127.0.0.1:8080/ --connections 64 --seconds 5
    basalt run --release tools/bench/http_load.bsl -- self --connections 800 --seconds 3      自己开一个服务器压（一个线程又问又答）

改了 std/http、std/io/event、std/io/net 以后各跑一遍 self：Windows、WSL、WSL 加 BASALT_NO_URING=1。要看的是最慢的那一次和
p99.9（几百个连接时是零点几秒），每秒几次跟机器的网络栈走——这台 Windows 上本机发一次就要 57 微秒（Python 也一样），WSL 里三四万次。
2027-01-01 头一回用就翻出：打开的文件到头服务器整个退出、一圈只接一个连接、监听的排队写死 128。
*//
import std.http;
import std.io;
import std.io.process.cli;
import std.io.terminal;
import std.core.collections.{HashMap};
import std.core.fmt;
import std.core.mem;
import std.core.seq;
import std.core.time.{Duration, Instant};

const Options = struct {
    url: []const u8,
    connections: u32 = 16,
    requests: u64 = 0, // 0 是不限（看 seconds）
    seconds: f64 = 5,
    body: ?[]const u8 = null, // 给了就是 POST
    bytes: u32 = 1024 // self 时回多大
};

// 延迟的直方图：按二进制的头 5 位分格（误差 3% 以内），一格一个计数，合起来、取分位数都不用留着每一次
const Histogram = struct {
    const sub = 32;
    const cells = 40 * sub;

    counts: [cells]u32 = #splat([cells]u32, 0),
    n: u64 = 0,
    sum: Duration = .{},
    most: Duration = .{},

    fn cell(ns: u64) usize {
        if (ns < sub) return ns as usize;
        const top = 63 - #clz(ns) as u64;
        const low = (ns >> (top - 5) as u6) & (sub - 1);
        return #min(((top - 4) * sub + low) as usize, cells - 1);
    }

    // 第 i 格从多少起
    fn floor(i: usize) Duration {
        if (i < sub) return .{ .ns = i as u64 };
        const top = i / sub + 4;
        return .{ .ns = ((sub + i % sub) as u64) << (top - 5) as u6 };
    }

    fn add(self: *Histogram, d: Duration) void {
        self.counts[cell(d.ns)] += 1;
        self.n += 1;
        self.sum += d;
        self.most = #max(self.most, d);
    }

    fn merge(self: *Histogram, o: *const Histogram) void {
        for *x, y in &self.counts, o.counts { x.* += y; }
        self.n += o.n;
        self.sum += o.sum;
        self.most = #max(self.most, o.most);
    }

    // p 是 0～1
    fn at(self: *const Histogram, p: f64) Duration {
        const want = #ceil(p * self.n as f64) as u64;
        var seen: u64 = 0;
        for c, i in self.counts, [0..) {
            seen += c;
            if (c != 0 and seen >= want) return floor(i);
        }
        return self.most;
    }
};

// 一个连接自己的账
const Tally = struct {
    times: Histogram = .{},
    bytes: u64 = 0,
    codes: HashMap(u16, u32) = .{},
    errors: HashMap(anyerror, u32) = .{}
};

const Run = struct {
    fs: io.Io,
    a: mem.Allocator,
    url: []const u8,
    o: *const Options,
    until: Instant,
    left: u64, // 还能问几次
    sent: u64 = 0,

    fn more(self: *Run) bool {
        if (self.o.requests != 0) {
            if (self.left == 0) return false;
            self.left -= 1;
        } else if (Instant.now() > self.until) return false;
        self.sent += 1;
        return true;
    }

    fn one(self: *Run, t: *Tally) void {
        var pool = http.Pool.init(self.a);
        defer pool.deinit();
        const client = http.Client{ .io = self.fs, .a = self.a, .pool = &pool };
        while (self.more()) {
            const from = Instant.now();
            self.ask(&client, t) catch |e| {
                t.errors.get_or_put(self.a, e, 0).* += 1;
                continue;
            };
            t.times.add(from.elapsed());
        }
    }

    fn ask(self: *Run, client: *const http.Client, t: *Tally) !void {
        var r = try client.fetch(self.url, if (self.o.body) |b| .{ .method = .post, .body = b } else .{});
        defer r.deinit();
        const got = try r.read_all(self.a, 1 << 26);
        defer mem.free(self.a, got);
        t.bytes += got.len;
        t.codes.get_or_put(self.a, r.status(), 0).* += 1;
    }
};

fn bench(fs: io.Io, a: mem.Allocator, url: []const u8, o: *const Options) !void {
    const start = Instant.now();
    var run = Run{ .fs, .a, .url, .o, .until = start + Duration.from_secs_f64(o.seconds), .left = o.requests };
    const each = mem.alloc(a, Tally, o.connections);
    defer mem.free(a, each);
    each.fill(.{});
    var g = io.Group.init(fs, a);
    defer g.deinit();
    for *t in each { try g.spawn(Run.one, .{ &run, t }); }
    g.wait();
    const took = start.elapsed();
    var all = Tally{};
    defer all.codes.deinit(a);
    defer all.errors.deinit(a);
    for *t in each {
        all.times.merge(&t.times);
        all.bytes += t.bytes;
        for k, n in t.codes { all.codes.get_or_put(a, k, 0).* += n; }
        for k, n in t.errors { all.errors.get_or_put(a, k, 0).* += n; }
        t.codes.deinit(a);
        t.errors.deinit(a);
    }
    report(&all, took);
}

fn report(t: *const Tally, took: Duration) void {
    const secs = took.secs();
    io.println($"{t.times.n} 次，{took}，每秒 {t.times.n as f64 / secs:,.0} 次、{fmt.bytes((t.bytes as f64 / secs) as u64)}");
    if (t.times.n != 0) {
        io.println($"平均 {Duration{ .ns = t.times.sum.ns / t.times.n }}，最慢 {t.times.most}");
        for p in [_]f64{ 0.5, 0.9, 0.99, 0.999 } { io.print($"  p{p * 100} {t.times.at(p)}"); }
        io.println("");
        bars(&t.times);
    }
    for c in seq.of(&t.codes).order_by(mem.c_allocator(), |e| => e.key) {
        io.print($"  {terminal.paint(c.key, .{ .fg = if (c.key < 400) .green else .red })} {c.value} 次");
    }
    for e in seq.of(&t.errors).order_by_desc(mem.c_allocator(), |e| => e.value) { io.print($"  {e.key} {e.value} 次"); }
    io.println("");
}

// 十来行的直方图：从最快到 p99.9，按倍数分
fn bars(h: *const Histogram) void {
    const lo = h.at(0).ns as f64;
    const hi = h.at(0.999).ns as f64;
    const rows = 10;
    var sums: [rows]u64 = #splat([rows]u64, 0);
    for c, i in h.counts, [0..) {
        if (c == 0) continue;
        const x = #log(#max(Histogram.floor(i).ns as f64, 1) / lo) / #log(hi / lo) * rows as f64;
        sums[#min(#max(x, 0) as usize, rows - 1)] += c;
    }
    const top = sums[0..].max() ?? 1;
    for n, i in sums, [0..) {
        const from = Duration{ .ns = (lo * #pow(hi / lo, i as f64 / rows as f64)) as u64 };
        const long = (n * 40 / top) as usize;
        io.println($"  {from:>10} {fmt.repeated("█", long)}{fmt.repeated(" ", 40 - long)} {n}");
    }
}

fn local(s: *const http.LocalServer, a: mem.Allocator, o: *const Options) !void {
    const url = fmt.alloc_print(a, $"http://127.0.0.1:{s.port}/");
    defer mem.free(a, url);
    try bench(s.fs, a, url, o);
}

pub fn main() !u8 {
    const a = mem.c_allocator();
    const o = cli.parse(Options);
    try io.run(|fs| => {
        if (o.url != "self") return bench(fs, a, o.url, &o);
        const page = mem.alloc(a, u8, o.bytes);
        defer mem.free(a, page);
        page.fill('x');
        return http.with_server(a, |req| => req.respond(200, &.{}, page), |s| => local(s, a, &o));
    });
    return 0;
}

test "直方图：格子的误差在 1/32 以内，分位数对" {
    for ns in [_]u64{ 0, 1, 31, 32, 33, 1000, 123456, 99999999, 5_000_000_000 } {
        const f = Histogram.floor(Histogram.cell(ns)).ns;
        try #expect(f <= ns and ns - f <= ns / 32);
    }
    var h = Histogram{};
    for i in [1 as u64 .. 1001) { h.add(.from_us(i)); }
    try #expect(h.n == 1000 and h.most == .from_ms(1));
    const mid = h.at(0.5).ns as f64 / 500_000;
    try #expect(mid > 0.96 and mid <= 1);
}
