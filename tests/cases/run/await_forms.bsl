// 无栈等待和普通枚举结果。虚拟时钟控制完成顺序，关闭计数确认每个子任务恰好退出一次。
// #output: all 7 hi any 1 20 finished 42 timeout timed_out closed 5
import std.io;
import std.core.co;
import std.core.mem;
import std.core.time;

const JobError = enum { canceled };
const Result = u32 | JobError;

async fn later(fs: io.Io, ms: u64, number: u32, closed: *u32) co.Task(Result) {
    #coro_on_close(|| => { closed.* += 1; });
    await_sleep(fs, .from_ms(ms)) catch return JobError.canceled;
    return number;
}

async fn greeting(fs: io.Io) co.Task([]const u8) {
    await_sleep(fs, .from_ms(1)) catch return "";
    return "hi";
}

fn number_of(result: Result) u32 {
    return switch (result) {
        u32 n => n,
        JobError => 0,
    };
}

async fn exercise(fs: io.Io) co.Task(void) {
    const start = time.Instant.now();
    var closed: u32 = 0;
    const .{ n, text } = await_all(fs, .{ later(fs, 5, 7, &closed), greeting(fs) });
    io.print($"all {number_of(n)} {text}");
    const first = await_any(fs, .{ later(fs, 200, 10, &closed), later(fs, 1, 20, &closed) });
    io.print($" any {first.index} {number_of(first.value)}");
    const quick = await_timeout(fs, .from_ms(200), later(fs, 2, 42, &closed));
    if (quick.status != .completed) #panic("missed completion");
    io.print($" finished {number_of(quick.value)}");
    const slow = await_timeout(fs, .from_ms(3), later(fs, 30000, 1, &closed));
    if (slow.status != .timed_out) #panic("missed timeout");
    const late = slow.value;
    if (late is JobError) {
        if (late != JobError.canceled) #panic("not canceled");
    } else {
        #panic("lost cancellation");
    }
    if (start.elapsed().ns != 11_000_000) #panic("timer outlived a finished task");
    io.println($" timeout {#tag_name(slow.status)} closed {closed}");
}

async fn delay(fs: io.Io, ms: u64) co.Task(void) {
    await_sleep(fs, .from_ms(ms)) catch return;
}

async fn short_task(fs: io.Io) co.Task(u32) {
    await_sleep(fs, .from_ms(1)) catch return 0;
    return 9;
}

async fn ordinary_failure() co.Task(Result) {
    return JobError.canceled;
}

// 普通联合保留各自的结果，返回一个枚举值不会取消其他任务。
async fn check_more(fs: io.Io) co.Task(void) {
    const .{ failed, ok } = await_all(fs, .{ ordinary_failure(), short_task(fs) });
    if (ok != 9 or number_of(failed) != 0) #panic("ordinary result canceled a sibling");
    const first = await_any(fs, .{ delay(fs, 200), delay(fs, 1) });
    if (first.index != 1) #panic("void task order");
    const timeout = await_timeout(fs, .from_ms(1), delay(fs, 200));
    if (timeout.status != .timed_out) #panic("void task timeout");
}

async fn blocking_check(fs: io.Io) co.Task(void) {
    const ready = await_timeout(fs, .from_secs(10), short_task(fs));
    if (ready.status != .completed or ready.value != 9) #panic("fast blocking task");
    const late = await_timeout(fs, .from_ms(0), short_task(fs));
    if (late.status != .timed_out or late.value != 9) #panic("lost late value");
}

async fn stream(fs: io.Io) co.Stream(u32) {
    const timed = await_timeout(fs, .from_ms(100), short_task(fs));
    yield timed.value;
}

async fn consume(fs: io.Io) co.Task(u32) {
    var sum: u32 = 0;
    for await n in stream(fs) { sum += n; }
    return sum;
}

async fn parent(fs: io.Io, closed: *u32) co.Task(void) {
    const result = await_timeout(fs, .from_ms(30000), later(fs, 20000, 1, closed));
    if (result.status == .timed_out or number_of(result.value) != 0) #panic("parent cancellation");
}

fn cancel_parent(fs: io.Io, a: mem.Allocator) void {
    var group = io.Group.init(fs, a);
    var closed: u32 = 0;
    group.spawn(parent, .{ fs, &closed }) catch #panic("spawn");
    fs.sleep(.from_ms(1)) catch #panic("sleep");
    group.cancel();
    group.wait();
    if (closed != 1) #panic("child still running");
}

pub fn main() void {
    // 普通标识符仍按局部声明解析。
    const await_all: Fn(u32) u32 = |n| => n + 1;
    if (await_all(4) != 5) #panic("shadowing");
    var sim = io.SimIo.init(mem.c_allocator(), .{});
    sim.run(exercise, .{sim.io()});
    sim.run(check_more, .{sim.io()});
    if (sim.run(consume, .{sim.io()}) != 9) #panic("stream");
    sim.run(cancel_parent, .{ sim.io(), mem.c_allocator() });
    sim.deinit();
    var ev = io.Evented.init(mem.c_allocator(), .{}) catch #panic("event loop");
    ev.run(cancel_parent, .{ ev.io(), mem.c_allocator() });
    ev.deinit();
    var task = blocking_check(io.blocking());
    task.run();
}
