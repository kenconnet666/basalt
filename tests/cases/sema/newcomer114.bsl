// 照别的语言的习惯写：稳定的排序、线程池几个线程、就地并行地改、换掉堆顶、把读取器读到头、连接上直接 print（2027-01-01）
import std.core.collections.{List, PriorityQueue};
import std.core.mem;
import std.io;
import std.thread.tasks;

const Job = struct { n: u32 };

fn read_all_of(r: io.Reader, a: mem.Allocator) ![]u8 {
    return io.read_all(r, a); // #error(S012): a reader or a connection reads itself to the end: 'r.read_all(a)'
}

fn talk(conn: *io.Connection) !void {
    try conn.print($"{1 + 1} ok\n"); // 拼好了一次发，能这么写
}

pub fn main() !void {
    const a = mem.c_allocator();
    var jobs = List(Job).init(a);
    defer jobs.deinit();
    jobs.items.stable_sort(a, |x, y| => x.n < y.n); // #error(S012): did you mean 'sort_stable'?
    jobs.items.sort_unstable_by(|x, y| => x.n < y.n); // #error(S012): did you mean 'sort_by'?
    const pool = try tasks.Pool.init(a, .{});
    defer pool.deinit();
    io.println($"{pool.num_threads()}"); // #error(S012): did you mean 'thread_count'?
    tasks.for_each(pool, jobs.items, |j| => { j.n += 1; }); // #error(S012): did you mean 'parallel_each'?
    var q = PriorityQueue(u32).init();
    defer q.deinit(a);
    q.push(a, 1);
    _ = q.heapreplace(2); // #error(S012): did you mean 'replace_top'?
}
