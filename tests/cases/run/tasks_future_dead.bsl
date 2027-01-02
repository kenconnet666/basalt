// Future 归组管：组结束以后再 wait 是错的，debug 档 panic（组结束时标成死的、在池子的隔离区里留一阵）
// WebAssembly 上也跑（没有线程：池子里的任务由等的那一方一个个做完）
// #exit: 101
// #output: panic: tasks.Future used after its group ended (a Future belongs to its group: wait for it inside the group)
import std.core.mem;
import std.thread.tasks;

fn forty_two() u32 {
    return 42;
}

pub fn main() !void {
    var pool = try tasks.Pool.init(mem.c_allocator(), .{ .threads = 1 });
    defer pool.deinit();
    var kept: ?*tasks.Future(#TypeOf(forty_two), #TypeOf(.{})) = null;
    try tasks.group(pool, |g| => {
        kept = try g.spawn(forty_two);
    });
    _ = kept.!.wait();
}
