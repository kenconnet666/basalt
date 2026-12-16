//*
同时等几个任务（std.md 第 3.3 节）：io.all 全部做完、结果按位置放进元组（不同的结果类型、错误照原样）；一项出错就取消其余的
（在睡的拿到 error.canceled），照样等它们退出；io.any 给出先做完的那个、其余的取消；结构化的取消：取消一个任务时
它里面起的任务一起取消。同一段代码跑在阻塞版上（阻塞版的取消只是记下：出错的那组等睡的那个睡完）
*//
// #output: blocking: all 7 hi | failed boom | any 1 20
// #output: evented: all 7 hi | failed boom canceled | any 1 20 canceled
// #output: nested canceled
import std.io;
import std.core.mem;
import std.core.co;

async fn seven(fs: io.Io) co.Task(u32) {
    await io.sleep_op(fs, .from_ms(5)) catch {};
    return 7;
}

async fn greet(fs: io.Io) co.Task([]const u8) {
    await io.sleep_op(fs, .from_ms(1)) catch {};
    return "hi";
}

const Boom = error{boom};

async fn fail_soon(fs: io.Io) co.Task(Boom!u32) {
    await io.sleep_op(fs, .from_ms(1)) catch {};
    return error.boom;
}

// 睡得久：被取消时记下来
async fn sleepy(fs: io.Io, ms: u64, value: u32, canceled: *bool) co.Task(io.Canceled!u32) {
    await io.sleep_op(fs, .from_ms(ms)) catch |e| {
        canceled.* = true;
        return e;
    };
    return value;
}

async fn exercise(fs: io.Io, name: []const u8) co.Task(void) {
    const .{ n, s } = await io.all(fs, .{ seven(fs), greet(fs) });
    io.print($"{name}: all {n} {s}");

    var canceled = false;
    const .{ bad, slow } = await io.all(fs, .{ fail_soon(fs), sleepy(fs, 200, 1, &canceled) });
    _ = slow catch 0;
    if (bad) |_| io.print(" | failed none") else |e| io.print($" | failed {#error_name(e)}");
    if (canceled) io.print(" canceled");

    var lost = false;
    var unused = false;
    const r = await io.any(fs, .{ sleepy(fs, 200, 10, &lost), sleepy(fs, 1, 20, &unused) });
    io.print($" | any {r.index} {r.value catch 0}");
    if (lost) io.print(" canceled");
    io.println("");
}

// 结构化的取消：parent 里起的 sleepy 挂在 parent 下面，取消 parent 时它一起取消
async fn parent(fs: io.Io, canceled: *bool) co.Task(void) {
    _ = await io.all(fs, .{sleepy(fs, 30000, 0, canceled)});
}

fn nested(fs: io.Io, a: mem.Allocator) anyerror!void {
    var canceled = false;
    var g = io.Group.init(fs, a);
    g.spawn(parent, .{ fs, &canceled }) catch |err| return err;
    fs.sleep(.from_ms(10)) catch |err| return err;
    g.cancel();
    g.wait();
    if (canceled) io.println("nested canceled") else io.println("nested not canceled");
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var b = exercise(io.blocking(), "blocking");
    b.run();

    var ev = io.Evented.init(a, .{}) catch |err| return err;
    ev.run(exercise, .{ ev.io(), "evented" });
    ev.run(nested, .{ ev.io(), a }) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}
