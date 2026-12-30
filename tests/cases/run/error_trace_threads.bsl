// #exit: 1
// #output: thread: not_found about 'gone/a.txt'
// #output: task: not_found about 'gone/b.txt'
// #output: group: bad_shape about 'c'
// #output: map: not_found about 'gone/1.txt'
// #output: future: not_found about 'gone/d.txt'
// #output: error.not_found: 'gone/e.txt'
// #output: error_trace_threads.bsl:23  load
// #output: error_trace_threads.bsl:60  main
// #not: wasm32（wasm32-wasip1 没有线程）
// 别的线程上出的错误，来路和说的是什么跟着结果一起回来：Thread.join、tasks 的 Future.wait、没人 wait 的（组交出它）、
// try_parallel_map（给次序最前的）、io.future
import std.core.mem;
import std.diag;
import std.heap;
import std.io;
import std.thread;
import std.thread.tasks;

const names = [_][]const u8{ "gone/1.txt", "gone/2.txt", "gone/3.txt", "gone/4.txt" };

fn load(path: []const u8) !usize {
    const data = try io.read_file(io.blocking(), heap.gpa(), path);
    defer mem.free(heap.gpa(), data);
    return data.len;
}

fn shape(name: []const u8) !void {
    errdefer diag.error_about(name);
    return error.bad_shape;
}

fn told(what: []const u8, e: anyerror) void {
    var buf: [200]u8 = undefined;
    io.println($"{what}: {e} about '{diag.error_said(&buf)}'");
}

pub fn main() !void {
    const a = heap.gpa();
    var t = try thread.spawn(a, .{}, load, .{"gone/a.txt"});
    if (t.join()) |_| {} else |e| told("thread", e);
    const pool = try tasks.Pool.init(a, .{ .threads = 3 });
    defer pool.deinit();
    tasks.group(pool, |g| => {
        const f = try g.spawn(load, .{"gone/b.txt"});
        if (f.wait()) |_| {} else |e| told("task", e);
    }) catch |e| told("nobody", e);

    tasks.group(pool, |g| => {
        _ = try g.spawn(shape, .{"c"});
    }) catch |e| told("group", e);

    if (tasks.try_parallel_map(pool, a, &names, load)) |_| {} else |e| told("map", e);

    const f = try io.future(io.blocking(), a, load, .{"gone/d.txt"});
    if (f.wait()) |_| {} else |e| told("future", e);

    // 带着它退出：打出来的是连着的一条
    var last = try thread.spawn(a, .{}, load, .{"gone/e.txt"});
    _ = try last.join();
}
