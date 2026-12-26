//*
大块内存是谁要的：读目标进程自己记的那张表（std.core.mem.owners：4 KB 以上的块，按要它的调用栈合起来）。

    const v = try heap_sites(d, a);                    // 现在：d 是 debugger.observe(a, pid)，或者 open_dump
    try (try HeapWatch.open(d)).record(1);             // 让它从现在起每块都记（平时占到 256 MB 才开始）
    profile.record(d, a, .{ .memory = true });         // 采样时顺带盯着：占用跟着时间怎么走、占得最多的那一刻是谁要的

占了多少只读一个数，随时能看；整张表有两兆，一两毫秒，涨到新高才拿（什么时候拿见 Peak）。
*//
import std.core.mem;
import std.core.mem.owners;
import std.core.time;
import std.core.collections.{List, RawList};

/// 一处占着内存的地方
pub const HeapSite = struct { live: u64, blocks: u64, total: u64, frames: []SourceFrame };

/// held 是现在占着的大块一共多少字节，from 是占到多少才开始记，missed 是没地方记的（调用栈的种类太多）
pub const HeapView = struct { held: u64, from: u64, missed: u64, sites: []HeapSite };

/// 刚拿回来的表：地址还没换成函数
pub const HeapShot = struct { held: u64, from: u64, missed: u64, sites: []const owners.Site };

/// 不是 basalt 写的、没有符号的，或者布局不是这一版的，open 是 error.not_found
pub const HeapWatch = struct {
    d: *Debugger,
    at: u64, // 它的 std.core.mem.owners.state 在哪

    pub fn open(d: *Debugger) !HeapWatch {
        const g = d.find_global("std.core.mem.owners.state") ?? return error.not_found;
        const self = HeapWatch{ .d, .at = g.at.address };
        const mine = owners.Owners{};
        if (try self.word("magic", u64) != mine.magic or try self.word("version", usize) != mine.version)
            return error.not_found;
        return self;
    }

    fn word(self: HeapWatch, comptime name: []const u8, T: type) !T {
        var room: [32]u8 = undefined;
        var fixed = mem.FixedBuffer.init(&room);
        const n = #size_of(T);
        const b = try self.d.read(fixed.allocator(), self.at + #offset_of(owners.Owners, name) as u64, n);
        if (b.len != n) return error.not_found;
        var v: T = 0;
        mem.copy((&v as [*]u8)[0..n], b);
        return v;
    }

    fn set(self: HeapWatch, comptime name: []const u8, v: usize) !void {
        var x = v;
        try os_poke(self.d, self.at + #offset_of(owners.Owners, name) as u64, (&x as [*]u8)[0..#size_of(usize)]);
    }

    /// 现在占着的大块一共多少；读不到（退出了）是 null
    pub fn held(self: HeapWatch) ?u64 {
        return (self.word("held", usize) catch return null) as u64;
    }

    /// 从现在起，每要够 step 字节记一次是谁要的；1 是每块都记
    pub fn record(self: HeapWatch, step: usize) !void {
        try self.set("step", step);
        try self.set("from", 0);
    }

    pub fn shot(self: HeapWatch, out: mem.Allocator) !HeapShot {
        const s = &(try read_as(self.d, out, owners.Owners, self.at, 1))[0];
        @allow(.deinit) // 在 out 里
        var sites = List(owners.Site).init(out);
        if (s.sites) |at| {
            for x in try read_as(self.d, out, owners.Site, #int_from_ptr(at) as u64, owners.max_sites) { // 散列表：空位也在里面
                if (x.live != 0) sites.push(x);
            }
        }
        return .{ .held = s.held as u64, .from = s.from as u64, .missed = s.missed as u64, .sites = sites.items };
    }
};

/// 大块内存是谁要的，现在
pub fn heap_sites(d: *Debugger, out: mem.Allocator) !HeapView {
    return describe_heap(d, out, &(try (try HeapWatch.open(d)).shot(out)));
}

/// 表里的地址换成函数、文件、行（进程已经退出了也行）
pub fn describe_heap(d: *Debugger, out: mem.Allocator, s: *const HeapShot) !HeapView {
    const sites = mem.alloc(out, HeapSite, s.sites.len);
    for *y, *x in sites, s.sites {
        @allow(.deinit) // 在 out 里
        var pcs = List(StackFrame).init(out);
        for pc, i in x.pcs[0..x.count], [0..) { // 全是返回地址：describe 不退第 0 帧，这里先退
            pcs.push(.{ .pc = pc as u64 - (if (i == 0) 1 else 0), .rsp = 0, .rbp = 0 });
        }
        y.* = .{
            .live = x.live as u64,
            .blocks = x.blocks as u64,
            .total = x.total as u64,
            .frames = try d.describe(out, pcs.items, 64)
        };
    }
    return .{ .held = s.held, .from = s.from, .missed = s.missed, .sites };
}

// 那个进程 addr 起的 n 个 T（布局和我们的一样）
fn read_as(d: *Debugger, out: mem.Allocator, T: type, addr: u64, n: usize) ![]T {
    const items = mem.alloc(out, T, n);
    const bytes = try d.read(out, addr, n * #size_of(T));
    if (bytes.len != n * #size_of(T)) return error.not_found;
    mem.copy((items.ptr as [*]u8)[0..bytes.len], bytes);
    return items;
}

/// 占用跟着时间怎么走的一点
pub const HeapPoint = struct { ms: u64, held: u64 };

/// 采样时顺带盯着：占用的线，占得最多的那一刻的表
pub const HeapTrace = struct {
    watch: HeapWatch,
    line: HeapLine,
    room: mem.Arena, // 最近一次的表
    best: ?HeapShot = null,
    peak: Peak = .{},
    best_ms: u64 = 0,
    step: usize = 1,

    pub fn open(d: *Debugger, a: mem.Allocator) !HeapTrace {
        const watch = try HeapWatch.open(d);
        try watch.record(1);
        return .{ .watch, .line = .{ .a }, .room = mem.Arena.init(a) };
    }

    pub fn deinit(self: *HeapTrace) void {
        self.line.points.deinit(self.line.a);
        self.room.deinit();
    }

    /// 过了 ms 毫秒：看一眼
    pub fn look(self: *HeapTrace, ms: u64) void {
        const held = self.watch.held() ?? return;
        self.line.add(ms, held);
        // 占得多了就记得粗一点：抓一次调用栈几微秒，大程序每块都抓会慢下来
        const step: usize = if (held > 512 << 20) 256 << 10 else if (held > 32 << 20) 64 << 10 else 1;
        if (step > self.step) {
            self.step = step;
            self.watch.set("step", step) catch {};
        }
        const start = time.Instant.now().ns;
        if (!self.peak.worth(held, start)) return;
        var next = mem.Arena.init(self.line.a);
        const s = self.watch.shot(next.allocator()) catch { next.deinit(); return; };
        // 占了多少是先读的，表有两兆：读到一半它放掉了的话，表里已经少了几块（跑 60 次碰到过 1 次，整张是空的）
        if (self.best != null and (self.watch.held() ?? 0) < s.held) { next.deinit(); return; }
        self.room.deinit();
        self.room = next;
        self.best = s;
        self.best_ms = ms;
        self.peak.took(held, start, time.Instant.now().ns);
    }
};

// 什么时候值得拿一次表：一路涨的时候多出二十分之一才拿；停在新高上了（连着两眼一样多）差一点也拿，
// 不然最高的那一刻常常差着最后几块。两次之间歇够上次花的两倍，不耽误采样
const Peak = struct {
    held: u64 = 0, // 拿到的那张表
    last: u64 = 0, // 上一眼
    rest_until: u64 = 0, // 纳秒

    fn worth(self: *Peak, held: u64, now: u64) bool {
        const settled = held == self.last;
        self.last = held;
        if (held <= self.held) return false;
        if (held > self.held + self.held / 20 + (64 << 10)) return true;
        return settled and now >= self.rest_until;
    }

    fn took(self: *Peak, held: u64, from: u64, to: u64) void {
        self.held = held;
        self.rest_until = to + (to - from) * 2;
    }
};

/// 一条不会越来越长的线：每 every 毫秒留最多的那一点，一直没变的一段只留两头，满了就两点并一点
pub const HeapLine = struct {
    a: mem.Allocator,
    points: RawList(HeapPoint) = .{},
    every: u64 = 1,

    const most = 2000;

    pub fn add(self: *HeapLine, ms: u64, held: u64) void {
        const n = self.points.items.len;
        if (n != 0 and ms / self.every == self.points.items[n - 1].ms / self.every) {
            const x = &self.points.items[n - 1];
            if (held > x.held) x.* = .{ .ms, .held };
            return;
        }
        if (n > 1 and self.points.items[n - 1].held == held and self.points.items[n - 2].held == held) {
            self.points.items[n - 1].ms = ms; // 一直没变的一段只留两头
            return;
        }
        if (n == most) {
            self.every *= 2;
            var k: usize = 0;
            for x in self.points.items {
                const old = if (k == 0) null else &self.points.items[k - 1];
                if (old) |y| if (y.ms / self.every == x.ms / self.every) {
                    if (x.held > y.held) y.* = x;
                    continue;
                };
                self.points.items[k] = x;
                k += 1;
            }
            self.points.items = self.points.items[0..k];
        }
        self.points.push(self.a, .{ .ms, .held });
    }
};

import std.core.testing;

test "占用的线：一毫秒里留最多的；满了两点并一点，最高的那点一直在" {
    var line = HeapLine{ .a = testing.allocator() };
    defer line.points.deinit(line.a);
    line.add(0, 5);
    line.add(0, 9);
    line.add(0, 3);
    try #expect(line.points.items.len == 1 and line.points.items[0].held == 9);
    for ms in [1..10000) { line.add(ms, if (ms == 7777) 100 else ms % 10); }
    try #expect(line.points.items.len <= 2000 and line.every == 8);
    var top: u64 = 0;
    var last: u64 = 0;
    for x, i in line.points.items, [0..) {
        top = #max(top, x.held);
        try #expect(i == 0 or x.ms > last);
        last = x.ms;
    }
    try #expect(top == 100 and last > 9990);
    const n = line.points.items.len;
    for ms in [20000..21000) { line.add(ms, 50); }
    try #expect(line.points.items.len == n + 2 and line.points.items[^1].ms > 20990); // 一直没变的只留两头
}

test "什么时候拿表：涨得多就拿；停在新高上，差一点也拿，刚拿过的先歇着；没到新高的不拿" {
    var p = Peak{};
    const mb: u64 = 1 << 20;
    try #expect(p.worth(25 * mb, 100));
    p.took(25 * mb, 100, 110);
    try #expect(!p.worth(26 * mb, 120)); // 还在涨
    try #expect(!p.worth(26 * mb, 125)); // 停了，还没歇够
    try #expect(p.worth(26 * mb, 150));
    p.took(26 * mb, 150, 160);
    try #expect(!p.worth(26 * mb, 900) and !p.worth(6 * mb, 910) and !p.worth(6 * mb, 920));
    try #expect(p.worth(40 * mb, 930)); // 一下多出很多：不等
}
