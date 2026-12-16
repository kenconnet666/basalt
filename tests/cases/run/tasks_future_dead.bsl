// Future 归组管：组结束以后再 wait 是错的，debug 档 panic（组结束时标成死的、在池子的隔离区里留一阵）
// #exit: 101
// #output: panic: tasks.Future used after its group ended (a Future belongs to its group: wait for it inside the group)
import std.core.mem;
import std.thread.tasks;

fn forty_two() u32 {
    return 42;
}

pub fn main() anyerror!void {
    var pool = tasks.Pool.init(mem.c_allocator(), .{ .threads = 1 }) catch |err| return err;
    var kept: ?*tasks.Future(#TypeOf(forty_two), #TypeOf(.{})) = null;
    tasks.group(pool, |g| => {
        kept = g.spawn(forty_two, .{}) catch |err| return err;
    }) catch |err| { pool.deinit(); return err; };
    _ = kept.?.wait();
    pool.deinit();
}
