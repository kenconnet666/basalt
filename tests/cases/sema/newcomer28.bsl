// 照直觉写文件、缓存、键值库的小程序时撞到的（2026-12-27）：标准库的包名、少写了元素类型、洞里转义了的引号
import std.os; // #error(S004): unknown standard package 'std.os': arguments, environment variables, exit codes and child processes are in 'std.io.process'
import std.strings; // #error(S004): text is '[]const u8' and has its methods with no import
import std.option; // #error(S004): there's nothing to import: a value that may be missing is '?T'
import std.toml; // #error(S004): the standard library has no module for it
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
