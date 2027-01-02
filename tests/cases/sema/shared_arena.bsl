//*
S121：一块区（Arena）的分配器交给几个线程同时用——Arena 不加锁，两个线程一起要内存会切到同一段。
*//
import std.core.collections.{List};
import std.core.mem;
import std.heap;
import std.thread;
import std.thread.{sync, tasks};

fn count(a: mem.Allocator, n: u32) void {
    var xs: List(u32) = .init(a);
    defer xs.deinit();
    for i in [0..n) { xs.push(i); }
}

// 区放在结构体的字段里再交给几个线程（2026-12-28：一个备份工具存出来的文件八回串一回，查了半天）
const Store = struct { a: mem.Allocator, names: usize = 0 };

fn save(s: *Store, pool: *tasks.Pool, names: []const []const u8, out: [][]const u8) void {
    tasks.parallel_for(pool, names.len, .{}, |range| => {
        for i in [range.start..range.end) {
            out[i] = mem.dupe(s.a, u8, names[i]); // #error(S121): 's.a' is one arena's memory used by all the threads this runs on
        }
    });
    for x, i in names, [0..) { out[i] = mem.dupe(s.a, u8, x); } // 自己这个线程用：没事
}

pub fn fill(pool: *tasks.Pool, names: []const []const u8, out: [][]const u8) void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    var s = Store{ .a = arena.allocator() };
    save(&s, pool, names, out);
}

// 参数没标 @arena，传进来的是区（2026-12-31：又一个备份工具，存出来的散列写花了、崩在写 JSON 那里）；
// 结果存进变量的也一样当场报：parallel_map 回来以前都是同时跑的
fn label(a: mem.Allocator, n: u32) ![]u8 {
    if (n == 0) return error.zero;
    return mem.alloc(a, u8, n);
}

fn labels(a: mem.Allocator, pool: *tasks.Pool, xs: []const u32) void {
    const out = tasks.parallel_map(pool, a, xs, |x| => mem.alloc(a, u8, x)); // #error(S121): 'a' is one arena's memory used by all the threads this runs on
    mem.free(a, out);
}

fn kept(@arena a: mem.Allocator, pool: *tasks.Pool, xs: []const u32) !usize {
    const out = try tasks.try_parallel_map(pool, a, xs, |x| => label(a, x)); // #error(S121): 'a' is one arena's memory handed to the threads this runs on
    return out.len;
}

// 算的时候各用各的，结果在锁里抄到外面那个区：轮着来的，不报（2027-01-01）；锁以前就用了的还是报
pub fn gather(@arena a: mem.Allocator, pool: *tasks.Pool, xs: []const u32, out: [][]u8) void {
    var m: sync.Mutex = .{};
    tasks.parallel_for(pool, xs.len, .{}, |r| => {
        for i in [r.start..r.end) {
            const n = xs[i] * 2;
            var g = m.lock();
            defer g.deinit();
            out[i] = mem.alloc(a, u8, n);
        }
    });
    tasks.parallel_for(pool, xs.len, .{}, |r| => { // #error(S121): 'a' is one arena's memory handed to the threads this runs on
        const early = mem.alloc(a, u8, r.end);
        var g = m.lock();
        defer g.deinit();
        out[r.start] = early;
    });
}

fn locked(a: mem.Allocator, pool: *tasks.Pool, xs: []const u32) void { // 给的都是带锁的
    const out = tasks.parallel_map(pool, a, xs, |x| => mem.alloc(a, u8, x));
    for x in out { mem.free(a, x); }
    mem.free(a, out);
}

pub fn hand_over(pool: *tasks.Pool, xs: []const u32) !void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    labels(arena.allocator(), pool, xs);
    locked(heap.gpa(), pool, xs);
    _ = try kept(arena.allocator(), pool, xs);
}

const Own = struct { a: mem.Allocator };

pub fn fine(s: *Own, pool: *tasks.Pool, names: []const []const u8, out: [][]const u8) void { // 里面放的是通用的分配器
    s.* = Own{ .a = heap.gpa() };
    tasks.parallel_for(pool, names.len, .{}, |range| => {
        for i in [range.start..range.end) { out[i] = mem.dupe(s.a, u8, names[i]); }
    });
}

pub fn main() !void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    var all = List(thread.Thread(void)).init(a);
    for i in [0 as u32..4) {
        all.push(try thread.spawn(a, .{}, count, .{ a, i })); // #error(S121): 'a' is one arena's memory handed to every thread this loop starts, and an Arena has no lock
        all.push(try thread.spawn(a, .{}, count, .{ arena.allocator(), i })); // #error(S121): 'arena' is one arena's memory
        all.push(try thread.spawn(a, .{}, |n: u32| => count(a, n), .{i})); // #error(S121): handed to every thread this loop starts
        all.push(try thread.spawn(a, .{}, count, .{ heap.gpa(), i })); // 带锁的
    }
    for *t in all.items { t.join(); }
    for i in [0 as u32..2) { // 这一轮里自己等完：没有同时
        var t = try thread.spawn(a, .{}, count, .{ a, i });
        t.join();
    }
    var one = try thread.spawn(heap.gpa(), .{}, count, .{ a, 3 }); // 整块交给一个线程
    one.join();
    const pool = try tasks.Pool.init(heap.gpa(), .{});
    defer pool.deinit();
    tasks.parallel_for(pool, 100, .{}, |r| => count(a, r.start as u32)); // #error(S121): handed to the threads this runs on
    tasks.parallel_for(pool, 100, .{}, |r| => { // 各有各的一块
        var own = mem.Arena.init(heap.gpa());
        defer own.deinit();
        count(own.allocator(), r.start as u32);
    });
}

// 隔着方法：lambda 里调的方法、它再往下叫的拿里头那块区要内存（2027-01-02：写网站生成器时真写出来的，以前只看得见 lambda 里直接用的）
const Shelf = struct {
    @arena a: mem.Allocator,
    lock: sync.Mutex = .{},
    names: []const []const u8 = &.{},

    fn render(self: *const Shelf, n: usize) usize { return self.filter(n).len; }

    fn filter(self: *const Shelf, n: usize) []u8 {
        const a = self.a;
        return mem.alloc(a, u8, n);
    }

    fn slowly(self: *Shelf, n: usize) usize {
        var g = self.lock.lock();
        defer g.deinit();
        return self.filter(n).len;
    }

    fn count(self: *const Shelf) usize { return self.names.len; }
};

pub fn pages(pool: *tasks.Pool, a: mem.Allocator, xs: []const usize, shelf: *Shelf) void {
    const one = tasks.parallel_map(pool, a, xs, |x| => shelf.render(x)); // #error(S121): 'shelf' is one arena's memory used by all the threads this runs on
    defer mem.free(a, one);
    const two = tasks.parallel_map(pool, a, xs, |x| => shelf.slowly(x) + shelf.count()); // 里头拿着锁的、不要内存的：不报
    defer mem.free(a, two);
    const three = tasks.parallel_map(pool, a, xs, |x| => {
        var arena = mem.Arena.init(mem.c_allocator());
        defer arena.deinit();
        const mine = Shelf{ .a = arena.allocator() }; // 每个线程自己一份
        return mine.render(x);
    });
    defer mem.free(a, three);
}

// 循环里起几个干活的线程，都拿着同一个结构体的指针
fn worker(shelf: *Shelf, n: usize) void { _ = shelf.render(n); }
fn counter(shelf: *Shelf, n: usize) void { _ = shelf.count() + n; }

pub fn workers(a: mem.Allocator, shelf: *Shelf) !void {
    var all = List(thread.Thread(void)).init(a);
    defer all.deinit();
    defer for *t in all.items { t.join(); }
    for i in [0 as usize..4) {
        all.push(try thread.spawn(a, .{}, worker, .{ shelf, i })); // #error(S121): 'shelf' is one arena's memory used by every thread this loop starts
        all.push(try thread.spawn(a, .{}, |n: usize| => { _ = shelf.render(n); }, .{i})); // #error(S121): 'shelf' is one arena's memory used by every thread this loop starts
        all.push(try thread.spawn(a, .{}, counter, .{ shelf, i })); // 不要内存的：不报
    }
}
