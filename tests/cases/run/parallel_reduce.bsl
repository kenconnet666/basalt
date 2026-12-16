// tasks.parallel_reduce（取代查询写法的 .par()，syntax.md 第 14.1 节）：每块从单位元起各自聚合（块里照常写查询），按块的先后合并——
// 和照顺序算的一样；收集的保序；池子没有线程时就地整段跑
// #output: sum 166666833333 same true
// #output: collect 3334 first 0 last 9999 ordered true
// #output: solo 4950
import std.io;
import std.core.mem;
import std.thread.tasks;
import std.core.collections.{List};

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var pool = tasks.Pool.init(a, .{ .threads = 3 }) catch |err| return err;

    const xs = mem.alloc(a, u64, 1000000) catch |err| { pool.deinit(); return err; };
    for *x, i in xs, [0..) { x.* = i as u64; }
    const total = tasks.parallel_reduce(pool, xs.len, .{ .min_range = 1000 }, 0 as u64, |r, acc| => {
        acc.* += from x in xs[r.start..r.end] where x % 3 == 0 select x into sum;
    }, |acc, part| => {
        acc.* += part;
    });
    const seq_total = from x in xs where x % 3 == 0 select x into sum;
    io.println($"sum {total} same {total == seq_total}");

    // 每块收进自己的 List，按块的先后接起来（保序）
    var got = tasks.parallel_reduce(pool, 10000, .{ .min_range = 100 }, List(u32){}, |r, part| => {
        for i in [r.start..r.end) {
            if (i % 3 == 0) part.push(a, i as u32) catch {};
        }
    }, |acc, part| => {
        acc.append_slice(a, part.items) catch {};
        var p = part;
        p.deinit(a);
    });
    var ordered = true;
    for v, i in got.items, [0..) { ordered = ordered and v == (i * 3) as u32; }
    io.println($"collect {got.items.len} first {got.items[0]} last {got.items[^1]} ordered {ordered}");

    var solo = tasks.Pool.init(a, .{ .threads = 0 }) catch |err| { got.deinit(a); mem.free(a, xs); pool.deinit(); return err; };
    const s = tasks.parallel_reduce(solo, 100, .{}, 0 as u32, |r, acc| => {
        for i in [r.start..r.end) { acc.* += i as u32; }
    }, |acc, part| => {
        acc.* += part;
    });
    io.println($"solo {s}");
    solo.deinit();
    got.deinit(a);
    mem.free(a, xs);
    pool.deinit();
}
