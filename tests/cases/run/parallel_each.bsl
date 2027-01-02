// tasks.parallel_each：就地改每个元素；会失败的给次序最前的那个错误
// #not: wasm32（印出有几个线程）
// #output: 0 1 4 81 9801
// #output: first bad: 7
// #output: threads 3
// #output: nobody called
import std.core.mem;
import std.io;
import std.thread.tasks;

const Job = struct { n: u64, done: u64 = 0 };

var first: u64 = 0;

fn half(j: *Job) !void {
    if (j.n % 10 == 7) return error.seven;
    j.done = j.n / 2;
}

pub fn main() !void {
    const a = mem.c_allocator();
    const pool = try tasks.Pool.init(a, .{ .threads = 2 });
    defer pool.deinit();
    var jobs: [100]Job = undefined;
    for *j, i in jobs, [0 as u64..) { j.* = .{ .n = i }; }
    tasks.parallel_each(pool, &jobs, |j| => { j.done = j.n * j.n; });
    io.println($"{jobs[0].done} {jobs[1].done} {jobs[2].done} {jobs[9].done} {jobs[99].done}");
    for *j in jobs { j.done = 0; }
    tasks.try_parallel_each(pool, &jobs, half) catch |e| {
        if (e != error.seven) return e;
        for *j in jobs { if (j.n % 10 == 7) { first = j.n; break; } } // 最前的那个是 7；它前面的都做完了
        for *j in jobs[0..7] { if (j.done != j.n / 2) return error.skipped; }
        io.println($"first bad: {first}");
    };
    io.println($"threads {pool.thread_count()}");
    tasks.parallel_each(pool, jobs[0..0], |_| => #panic("called"));
    io.println("nobody called");
}
