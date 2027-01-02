// tasks.parallel_reduce（取代查询写法的 .par()，syntax.md 第 14.1 节）：每块从单位元起各自聚合（块里照常写查询），按块的先后合并——
// WebAssembly 上也跑（没有线程：池子里的任务由等的那一方一个个做完）
// 和照顺序算的一样；收集的保序；池子没有线程时就地整段跑
// #output: sum 166666833333 same true
// #output: collect 3334 first 0 last 9999 ordered true
// #output: solo 4950
import std.io;
import std.core.seq;
import std.core.mem;
import std.thread.tasks;
import std.core.collections.{RawList};

pub fn main() !void {
    const a = mem.c_allocator();
    var pool = try tasks.Pool.init(a, .{ .threads = 3 });

    defer pool.deinit();
    const xs = mem.alloc(a, u64, 1000000);
    defer mem.free(a, xs);
    for *x, i in xs, [0..) { x.* = i as u64; }
    const total = tasks.parallel_reduce(pool, xs.len, .{ .min_range = 1000 }, 0 as u64, |r, acc| => {
        acc.* += seq.items(xs[r.start..r.end]).filter(|x| => x % 3 == 0).sum();
    }, |acc, part| => {
        acc.* += part;
    });
    const seq_total = seq.items(xs[0..]).filter(|x| => x % 3 == 0).sum();
    io.println($"sum {total} same {total == seq_total}");

    // 每块收进自己的 List，按块的先后接起来（保序）
    var got = tasks.parallel_reduce(pool, 10000, .{ .min_range = 100 }, RawList(u32){}, |r, part| => {
        for i in [r.start..r.end) {
            if (i % 3 == 0) part.push(a, i as u32);
        }
    }, |acc, part| => {
        acc.append_slice(a, part.items);
        var p = part;
        p.deinit(a);
    });
    defer got.deinit(a);
    var ordered = true;
    for v, i in got.items, [0..) { ordered = ordered and v == (i * 3) as u32; }
    io.println($"collect {got.items.len} first {got.items[0]} last {got.items[^1]} ordered {ordered}");

    var solo = try tasks.Pool.init(a, .{ .threads = 0 });
    const s = tasks.parallel_reduce(solo, 100, .{}, 0 as u32, |r, acc| => {
        for i in [r.start..r.end) { acc.* += i as u32; }
    }, |acc, part| => {
        acc.* += part;
    });
    io.println($"solo {s}");
    solo.deinit();
}
