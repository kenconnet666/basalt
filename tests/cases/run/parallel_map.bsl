// tasks.parallel_map：每个元素并行算一遍，结果照原来的次序；会失败的一个个看；一个元素也没有的给空的
// WebAssembly 上也跑（没有线程：池子里的任务由等的那一方一个个做完）
// #output: 0 1 4 9 81 9801
// #output: ok 5, odd one is not_found
// #output: 0
// #output: 3 all halved, last 6
// #output: not_found
import std.heap;
import std.io;
import std.core.mem;
import std.thread.tasks;

fn half(n: u32) !u32 {
    return if (n % 2 == 0) n / 2 else error.not_found;
}

pub fn main() !void {
    const a = heap.gpa();
    const pool = try tasks.Pool.init(a, .{ .threads = 3 });
    defer pool.deinit();
    const xs = mem.alloc(a, u32, 100);
    defer mem.free(a, xs);
    for *x, i in xs, [0..) { x.* = i as u32; }
    const squares = tasks.parallel_map(pool, a, xs, |x| => x * x);
    defer mem.free(a, squares);
    io.println($"{squares[0]} {squares[1]} {squares[2]} {squares[3]} {squares[9]} {squares[99]}");
    const halves = tasks.parallel_map(pool, a, xs[9..11], half);
    defer mem.free(a, halves);
    const why = if (halves[0]) |_| error.none else |e| e;
    io.println($"ok {try halves[1]}, odd one is {why}");
    const none = tasks.parallel_map(pool, a, xs[0..0], |x| => x);
    defer mem.free(a, none);
    io.println($"{none.len}");

    // 有一个失败就算整个失败的
    const all = try tasks.try_parallel_map(pool, a, &[_]u32{ 8, 10, 12 }, half);
    defer mem.free(a, all);
    io.println($"{all.len} all halved, last {all[2]}");
    if (tasks.try_parallel_map(pool, a, xs, |x| => half(x))) |_| {
        io.println("nothing failed?");
    } else |e| {
        io.println($"{e}");
    }
}
