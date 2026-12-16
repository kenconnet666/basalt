// 任务跑了很久不让出（多半是在任务里阻塞地等 IO）：debug 档警告一次（Options.slow_task_ms；这里设成 1 毫秒，任务睡 20 毫秒）
// #output: warn: tasks: a task ran
// #output: done 2
import std.io;
import std.core.mem;
import std.diag.log;
import std.core.time;
import std.thread.tasks;
import std.thread;

fn slow() u32 {
    thread.sleep(time.Duration.from_ms(20));
    return 1;
}

pub fn main() anyerror!void {
    log.output = io.stdout(); // 用例比对标准输出
    var pool = tasks.Pool.init(mem.c_allocator(), .{ .threads = 1, .slow_task_ms = 1 }) catch |err| return err;
    var total: u32 = 0;
    tasks.group(pool, |g| => {
        const a = g.spawn(slow, .{}) catch |err| return err;
        const b = g.spawn(slow, .{}) catch |err| return err;
        total = a.wait() + b.wait(); // 第二个也慢：只警告一次
    }) catch |err| { pool.deinit(); return err; };
    io.println($"done {total}");
    pool.deinit();
}
