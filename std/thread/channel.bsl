//*
通道：线程之间交东西的队列，有界、多生产多消费。满了放的人等，空了取的人等；关上以后放不进去，剩下的还能取完（同 Go 的 chan、Rust 的
sync_channel）。拿锁、会睡；不许睡的地方（实时线程）用 lockfree 的 SpscRing、MpmcQueue。

    var jobs = thread.Channel(Job).init(a, 16);
    defer jobs.deinit();
    const t = try thread.spawn(a, .{}, worker, .{&jobs});
    defer t.join();
    try jobs.send(.{ .id = 1 });        // 满了等；关了是 error.closed
    jobs.close();                       // 不再有新的了

    fn worker(jobs: *thread.Channel(Job)) void {
        while (jobs.recv()) |job| run(job);     // 空了等；关了而且取完了是 null，循环就结束
    }

放进去的是值本身：里面带着要放掉的内存的，谁取走谁放；没取完就 deinit 的，剩下的先自己取出来。
*//

import std.core.mem;
import std.core.time;
import .sync.{Condition, Mutex};

pub const Channel(T: type) = struct {
    a: mem.Allocator,
    ring: []T,
    first: usize = 0, // 最早放的在哪一格
    len: usize = 0, // 里面有几个
    closed: bool = false,
    m: Mutex = .{},
    room: Condition = .{}, // 腾出地方了
    ready: Condition = .{}, // 有东西了
    givers: u32 = 0, // 有几个在等地方、等东西：没人等就不用叫（叫一次是一次系统调用）
    takers: u32 = 0,

    /// 最多放 capacity 个（至少 1）
    pub fn init(a: mem.Allocator, capacity: usize) Self {
        return .{ .a, .ring = mem.alloc(a, T, #max(capacity, 1)) };
    }

    /// 没有线程在用它了才能放掉
    @arena
    pub fn deinit(self: *Self) void {
        mem.free(self.a, self.ring);
        self.ring = &.{};
    }

    /// 放一个；满了等到有地方。关了是 error.closed（这一个没放进去）
    pub fn send(self: *Self, v: T) !void {
        var g = self.m.lock();
        defer g.deinit();
        while (self.len == self.ring.len and !self.closed) {
            self.givers += 1;
            self.room.wait(&g);
            self.givers -= 1;
        }
        if (self.closed) return error.closed;
        self.put(v);
    }

    /// 放一个，不等：满了、关了是 false
    pub fn try_send(self: *Self, v: T) bool {
        var g = self.m.lock();
        defer g.deinit();
        if (self.closed or self.len == self.ring.len) return false;
        self.put(v);
        return true;
    }

    /// 取一个；空了等到有。关了而且取完了是 null
    pub fn recv(self: *Self) ?T {
        var g = self.m.lock();
        defer g.deinit();
        while (self.len == 0 and !self.closed) {
            self.takers += 1;
            self.ready.wait(&g);
            self.takers -= 1;
        }
        return self.take();
    }

    /// 取一个，不等：空的是 null
    pub fn try_recv(self: *Self) ?T {
        var g = self.m.lock();
        defer g.deinit();
        return self.take();
    }

    /// 取一个，最多等 d；到时候还没有、或者关了而且取完了是 null
    pub fn recv_timeout(self: *Self, d: time.Duration) ?T {
        const start = time.Instant.now();
        var g = self.m.lock();
        defer g.deinit();
        while (self.len == 0 and !self.closed) {
            const gone = start.elapsed();
            if (gone.ns >= d.ns) break;
            self.takers += 1;
            _ = self.ready.wait_timeout(&g, .{ .ns = d.ns - gone.ns });
            self.takers -= 1;
        }
        return self.take();
    }

    /// 不再放新的了：等着放的都得到 error.closed，等着取的把剩下的取完。关两次没关系
    pub fn close(self: *Self) void {
        var g = self.m.lock();
        defer g.deinit();
        self.closed = true;
        if (self.givers > 0) self.room.broadcast();
        if (self.takers > 0) self.ready.broadcast();
    }

    /// 这会儿里面有几个（别的线程随时在改，只当参考）
    pub fn count(self: *Self) usize {
        var g = self.m.lock();
        defer g.deinit();
        return self.len;
    }

    // 下面两个拿着锁调
    fn put(self: *Self, v: T) void {
        self.ring[(self.first + self.len) % self.ring.len] = v;
        self.len += 1;
        if (self.takers > 0) self.ready.signal();
    }

    fn take(self: *Self) ?T {
        if (self.len == 0) return null;
        const v = self.ring[self.first];
        self.first = (self.first + 1) % self.ring.len;
        self.len -= 1;
        if (self.givers > 0) self.room.signal();
        return v;
    }
};

import std.core.atomic.{Atomic};
import std.core.testing;
import .thread;

test "通道：先进先出，满了放不进，关上以后剩下的还能取完" {
    var c = Channel(u32).init(testing.allocator(), 3);
    defer c.deinit();
    for i in [0 as u32 .. 3) { try c.send(i); }
    try #expect(!c.try_send(9) and c.count() == 3);
    try #expect(c.recv() == 0);
    try #expect(c.try_send(3)); // 绕回开头那一格
    c.close();
    try #expect_error(error.closed, c.send(4));
    try #expect(!c.try_send(4));
    for want in [1 as u32 .. 4) { try #expect(c.recv() == want); }
    try #expect(c.recv() == null and c.try_recv() == null);
}

test "通道：等不到的按时回来" {
    var c = Channel(u8).init(testing.allocator(), 1);
    defer c.deinit();
    const start = time.Instant.now();
    try #expect(c.recv_timeout(.from_ms(15)) == null);
    try #expect(start.elapsed().ms() >= 14);
    try c.send(7);
    try #expect(c.recv_timeout(.from_ms(1000)) == 7);
}

test "通道：几个线程放、几个线程取，一个不多一个不少" {
    const a = testing.allocator();
    var c = Channel(u64).init(a, 4);
    defer c.deinit();
    var sum: Atomic(u64) = .init(0);
    var many: Atomic(u64) = .init(0);
    const give = |c: *Channel(u64), from: u64| => { for i in [from .. from + 500) { c.send(i) catch return; } };
    const take = |c: *Channel(u64), sum: *Atomic(u64), many: *Atomic(u64)| => {
        while (c.recv()) |v| {
            _ = sum.fetch_add(v, .relaxed);
            _ = many.fetch_add(1, .relaxed);
        }
    };
    var givers: [4]thread.Thread(void) = undefined;
    var takers: [3]thread.Thread(void) = undefined;
    for *t in &takers { t.* = try thread.spawn(a, .{}, take, .{ &c, &sum, &many }); }
    for *t, i in &givers, [0 as u64 ..) { t.* = try thread.spawn(a, .{}, give, .{ &c, i * 1000 }); }
    for *t in &givers { t.join(); }
    c.close(); // 都放完了：取的把剩下的取完就结束
    for *t in &takers { t.join(); }
    try #expect(many.load(.relaxed) == 2000);
    try #expect(sum.load(.relaxed) == 4 * (499 * 500 / 2) + 500 * (0 + 1000 + 2000 + 3000));
}
