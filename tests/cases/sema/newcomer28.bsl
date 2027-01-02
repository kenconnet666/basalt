// 照直觉写文件、缓存、键值库的小程序时撞到的（2026-12-27）：标准库的包名、少写了元素类型、洞里转义了的引号
import std.os; // #error(S004): unknown standard package 'std.os': arguments, environment variables, exit codes and child processes are in 'std.io.process'
import std.strings; // #error(S004): text is '[]const u8' and has its methods with no import
import std.option; // #error(S004): there's nothing to import: a value that may be missing is '?T'
import std.toml; // #error(S004): 'toml' is a module of the package std.core, import 'std.core.toml'
import std.yaml; // #error(S004): 'yaml' is a module of the package std.core, import 'std.core.yaml'
import std.ini; // #error(S004): the standard library has no module for it
import std.io;
import std.heap;
import std.crypto;
import std.core.mem;
import std.core.testing;
import std.core.time;
import std.thread.sync;
import std.core.collections.{HashMap, List, RawList};
import std.core.seq;

pub fn main() !void {
    const a = heap.gpa();
    const xs = [_]u32{ 1, 2, 3 };
    const copy = mem.dupe(a, &xs); // #error(S010): 'T' is the type of an element, write it after the allocator: '(a, u32, …)'
    const buf = mem.alloc(a, 100); // #error(S010): write it after the allocator: '(a, T, …)'
    const text = mem.dupe(a, "hi"); // #error(S010): '(a, u8, …)'
    const sum = crypto.sha256(text); // #error(S012): the digest in one call is 'crypto.Sha256.hash(data)'
    var ages: HashMap([]const u8, u32) = .{};
    io.println($"{ages.get(\"ada\")}"); // #error(L001): a quote inside '{…}' is written plainly, without the '\': the hole is ordinary code
    const n = try "12".parse_int(u32); // #error(S012): write 'fmt.parse_int(u32, "12")'
    const f = try io.File.open(io.blocking(), "x", .{});
    try f.fsync(io.blocking()); // #error(S012): File has no method 'fsync'; did you mean 'sync'?
}

const Queue = struct {
    lock: sync.Mutex = .{},
    n: u32 = 0,

    fn add(self: *Queue) void {
        { // #error(P001): to hold a lock for a few statements only: 'self.lock.with_lock(|| => { … })'
            var g = self.lock.lock();
            defer g.deinit();
            self.n += 1;
        }
    }
};

pub fn check() !void { // 差不多相等；整数没有小数点后面的
    const t0 = time.Instant.now();
    try testing.expect_near(0.1 + 0.2, 0.3, 0.001); // #error(S012): 'try #expect(math.approx_eq(a, b, 0.001))'
    io.println($"{t0.elapsed().ms():.1}"); // #error(S002): this is u64, a whole number: leave the '.N' out, or make it a float ('x as f64')
}

const Lines = struct { all: List([]const u8), raw: RawList([]const u8) };

fn join(a: mem.Allocator, src: []const u8, last: bool) Lines { // 往后面接文字、按文字找、两种列表互换
    var out = List(u8).init(a);
    out.append(if (last) "." else ", "); // #error(S012): a piece of text goes on the end with 'append_slice(s)'
    if (src.find("**")) |at| out.print($"{at}"); // #error(S012): plain text is looked for with 'index_of(…)': its position, or null
    const found = seq.of(src.split("\n")).collect(a);
    return .{
        .all = found, // #error(S002): a RawList doesn't keep its allocator: 'x.with_allocator(a)' gives the List
        .raw = List([]const u8).init(a) // #error(S002): a RawList doesn't keep an allocator: 'x.to_raw()' gives it the same memory
    };
}

const F3 = #Vector(3, f32);

fn vectors(p: F3, q: F3, t: f32) f32 { // 向量照别的语言写的方法、当一个 bool 比
    if (p == q) return 0; // #error(S002): '#reduce_and(v == w)' is whether all of them are true
    if (p != q) return 0; // #error(S002): '#reduce_or(v != w)' is whether any of them differs
    if (#all(p == q)) return 1; // #error(S001): whether a mask (a vector of bools, 'v < w') is true in every place is '#reduce_and(m)'
    const n = p.normalized(); // #error(S012): write 'math.normalize(p)' (import std.core.math)
    const m = p.lerp(q, t); // #error(S012): write 'p + (q - p) * #splat(t)'
    _ = #max(t); // #error(S010): '#max' takes two values or more, got 1
    return p.distance(q); // #error(S012): write 'math.length(p - q)' (import std.core.math)
}

fn next(n: u32) !u32 { return if (n > 3) error.done else n + 1; }
fn maybe(n: u32) !?u32 { return next(n); } // #error(S002): put 'try' in front: the error goes on by itself, and the value fits
