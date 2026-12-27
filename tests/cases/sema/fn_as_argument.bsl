// 函数名写在不是函数类型的地方：它返回的正是这里要的，说忘了调它；不是，说这里要的是什么（多半是实参的次序、个数不对）
import std.io;
import std.core.mem;
import std.thread;

fn worker() void {}

fn count() i32 {
    return 3;
}

fn twice(n: i32) i32 {
    return n * 2;
}

pub fn main() !void {
    const a = mem.c_allocator();
    var t = try thread.spawn(worker, .{}, worker, .{}); // #error(S006): expected Allocator, found the function 'worker'
    _ = thread.spawn(worker, .{}) catch return; // #error(S010): 'spawn' takes 3 to 4 arguments, got 2: its parameters are (a, opts, f, args = .{})
    t.join();
    const n: i32 = count; // #error(S006): 'count' is a function: to use what it returns, call it ('count()')
    io.println($"{twice(count)} {n}"); // #error(S006): 'count' is a function: to use what it returns, call it ('count()')
    var ok = try thread.spawn(a, .{}, worker, .{});
    ok.join();
}
