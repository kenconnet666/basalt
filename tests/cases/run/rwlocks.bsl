// 读写锁的几种偏向（std.md 第 2.2.2 节）：RwLock（写优先）、ReaderRwLock（读优先）、FairRwLock（先来先得）、
// UpgradableRwLock（读着看、要改时升级）、ShardedRwLock（读者各锁一片）；SeqLock(T)（读者不挡写者、读到一半被改就重读）、
// Lazy(T)（第一次用时才算、只算一次）、RwLocked(T, 锁的种类)。四个线程又读又写：读到的两个数总是一样、写的次数一个不少
// #output: RwLock writes 2000 torn 0
// #output: ReaderRwLock writes 2000 torn 0
// #output: FairRwLock writes 2000 torn 0
// #output: UpgradableRwLock writes 2000 torn 0
// #output: ShardedRwLock writes 2000 torn 0 size 1024
// #output: seqlock torn 0 last 20000
// #output: lazy 42 made 1
// #output: locked 7 fair try true false true
// #release
import std.io;
import std.core.mem;
import std.thread.sync;
import std.thread;

const Harness(L: type) = struct {
    lock: L = .{},
    a: u32 = 0, // 写者一起改的两个数：读者看到的应该总是一样
    b: u32 = 0,
    torn: u32 = 0,
    writes: u32 = 0,

    fn worker(self: *Self) void {
        for (0..5000) |i| {
            if (i % 10 == 0) {
                self.write_once(i);
            } else {
                var g = self.lock.read();
                defer g.deinit();
                if (self.a != self.b) _ = #atomic_rmw(&self.torn, .add, 1, .relaxed);
            }
        }
    }

    fn write_once(self: *Self, i: usize) void {
        if (L == sync.UpgradableRwLock and i % 20 == 0) { // 一半经升级
            var u = self.lock.read_upgradable();
            defer u.deinit();
            var w = u.upgrade();
            defer w.deinit();
            self.bump();
            return;
        }
        var g = self.lock.write();
        defer g.deinit();
        self.bump();
    }

    fn bump(self: *Self) void {
        self.a += 1;
        for (0..20) |_| #spin_hint();
        self.b += 1;
        self.writes += 1;
    }

    fn run(self: *Self, a: mem.Allocator) anyerror!void {
        var ts: [4]thread.Thread(void) = undefined;
        for (&ts) |*t| t.* = thread.spawn(a, .{}, Self.worker, .{self}) catch |err| return err;
        for (&ts) |*t| t.join();
    }
};

fn check(L: type, name: []const u8, a: mem.Allocator) anyerror!void {
    const h = mem.create(a, Harness(L)) catch |err| return err;
    defer mem.destroy(a, h);
    h.* = .{};
    h.run(a) catch |err| return err;
    if (L == sync.ShardedRwLock) {
        io.println($"{name} writes {h.writes} torn {h.torn} size {#size_of(L)}");
    } else {
        io.println($"{name} writes {h.writes} torn {h.torn}");
    }
}

// SeqLock：写者一直写 (x, -x)，读者读到的两个加起来应该总是 0
const Pair = struct {
    x: i64,
    y: i64,
};

var seq: sync.SeqLock(Pair) = .{};
var seq_torn: u32 = 0;
var seq_done: u32 = 0;

fn seq_writer() void {
    for (1..20001) |i| seq.store(.{ .x = i as i64, .y = -(i as i64) });
    #atomic_store(&seq_done, 1, .release);
}

fn seq_reader() void {
    while (#atomic_load(&seq_done, .acquire) == 0) {
        const p = seq.load();
        if (p.x + p.y != 0) _ = #atomic_rmw(&seq_torn, .add, 1, .relaxed);
    }
}

var made: u32 = 0;

fn make_answer() u64 {
    _ = #atomic_rmw(&made, .add, 1, .relaxed);
    for (0..1000) |_| #spin_hint(); // 慢一点：别的线程赶上来一起等
    return 42;
}

var answer: sync.Lazy(u64) = .{ .make = make_answer };
var lazy_sum: u64 = 0;

fn lazy_user() void {
    _ = #atomic_rmw(&lazy_sum, .add, answer.get().*, .relaxed);
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    check(sync.RwLock, "RwLock", a) catch |err| return err;
    check(sync.ReaderRwLock, "ReaderRwLock", a) catch |err| return err;
    check(sync.FairRwLock, "FairRwLock", a) catch |err| return err;
    check(sync.UpgradableRwLock, "UpgradableRwLock", a) catch |err| return err;
    check(sync.ShardedRwLock, "ShardedRwLock", a) catch |err| return err;

    var w = thread.spawn(a, .{}, seq_writer, .{}) catch |err| return err;
    var rs: [3]thread.Thread(void) = undefined;
    for (&rs) |*t| t.* = thread.spawn(a, .{}, seq_reader, .{}) catch |err| return err;
    w.join();
    for (&rs) |*t| t.join();
    io.println($"seqlock torn {seq_torn} last {seq.load().x}");

    var ls: [4]thread.Thread(void) = undefined;
    for (&ls) |*t| t.* = thread.spawn(a, .{}, lazy_user, .{}) catch |err| return err;
    for (&ls) |*t| t.join();
    io.println($"lazy {lazy_sum / 4} made {made}");

    // 带数据的读写锁换成公平的；FairRwLock 的 try：拿着读锁时别的读者能进、写者不能
    var table: sync.RwLocked(u32, sync.FairRwLock) = .{ .value = 0 };
    {
        var g = table.write();
        defer g.deinit();
        g.value.* = 7;
    }
    var r = table.read();
    const seen = r.value.*;
    const r2 = table.l.try_read();
    const reader_ok = r2 != null;
    if (r2) |g2| {
        var gg = g2;
        gg.deinit();
    }
    const writer_blocked = table.l.try_write() == null;
    r.deinit();
    const writer_after = if (table.l.try_write()) |g3| blk: {
        var gg = g3;
        gg.deinit();
        break :blk true;
    } else false;
    io.println($"locked {seen} fair try {reader_ok} {!writer_blocked} {writer_after}");
}
