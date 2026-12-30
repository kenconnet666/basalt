// 照新手的写法写一个去重的备份工具撞出来的提示（2026-12-29）：说清这里怎么写
// #not: wasm32（wasm32-wasip1 没有线程）
import std.core.collections.{List};
import std.core.mem;
import std.core.time;
import std.heap;
import std.io;
import std.thread.tasks;

const File = struct { path: []const u8, size: u64 };

fn after(xs: []const u8, from: usize) u64 {
    var n: u64 = 0;
    for x, i in xs[from..], [from..] { n += x + i; } // #error(P001): nothing is written where it ends, so there's no last one to take: write '[lo..)'
    if (n in [..5]) n = 5; // #error(P001): nothing is written where it starts, so there's no first one to take: write '(..hi]', or '[0..hi)' to count from 0
    return n;
}

fn total(files: []const File, n: usize) u64 {
    const old = files.split_at(n); // #error(S012): slicing does it: 'xs[0..n]' and 'xs[n..]' (neither copies)
    _ = old;
    return files.sum(|f| => f.size); // #error(S010): it takes the numbers themselves; for something of each one 'seq.items(files).map(|f| => f.size).sum()' (import std.core.seq)
}

fn stamp(a: mem.Allocator, now: time.DateTime) ![]u8 {
    return now.format(a, "%Y-%m-%d"); // #error(S010): it's what '{x}' calls to write itself; a layout of your own goes to 'to_text': 't.to_text(a, "yyyy-MM-dd HH:mm")'
}

fn save(path: []const u8, data: []const u8) !void {
    try io.write_file_atomic(io.blocking(), heap.gpa(), path, data); // #error(S012): 'write_atomic'
}

fn length(path: []const u8) !usize {
    const data = try io.read_file(io.blocking(), heap.gpa(), path);
    defer mem.free(heap.gpa(), data);
    return data.len;
}

fn all(a: mem.Allocator, pool: *tasks.Pool, paths: []const []const u8) !usize {
    const sizes = try tasks.parallel_map(pool, a, paths, length); // #error(S002): each of them may have failed, not the whole; look at them one by one: 'for r in rs { const v = try r; … }'
    return sizes.len;
}

// 几个线程同时用一块区
fn names(pool: *tasks.Pool, paths: []const []const u8) !void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    _ = try tasks.try_parallel_map(pool, heap.gpa(), paths, |p| => { // #error(S121): 'a' is one arena's memory handed to the threads this runs on
        const n = try length(p);
        return mem.dupe(a, u8, p[0..#min(n, p.len)]);
    });
}
