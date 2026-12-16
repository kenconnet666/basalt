// 事件版 Io（io.Evented，std.md 第 3.3 节）：同一段收 Io 的代码跑在阻塞版和事件版上；io.Group 起几个并发的、wait 等全部做完；
// 事件版里 sleep 是计时器（按到期的先后叫醒，和起的先后无关）、文件读写交给 IOCP / io_uring、Group.wait 等的是 futex；
// 很多协程同时睡；run 的返回值
// 阻塞版的 sleep 是在各自的线程里睡：机器忙时（CI 里几十个用例一起跑）醒的先后不定，只查都醒了（排好再打）；事件版按到期的先后叫醒
// #output: blocking: woke 1 2 3 | file 12 hello evented
// #output: evented: woke 1 3 2 | file 12 hello evented
// #output: many: 1000 | result 7
import std.io;
import std.core.mem;

const Log = struct {
    order: [8]u32 = undefined,
    n: u32 = 0,
};

fn sleeper(fs: io.Io, ms: u64, id: u32, log: *Log) void {
    fs.sleep(.from_ms(ms)) catch return;
    const k = #atomic_rmw(&log.n, .add, 1, .seq_cst); // 阻塞版里几个线程同时记
    log.order[k] = id;
}

// 两个并发的写同一个文件的不同段，再整个读回来
fn writer(fs: io.Io, f: io.File, at: u64, text: []const u8) void {
    var done: usize = 0;
    while (done < text.len) done += fs.write_at(f, text[done..], at + done) catch unreachable;
}

fn exercise(fs: io.Io, a: mem.Allocator, name: []const u8, ordered: bool) anyerror!void {
    var log = Log{};
    {
        var g = io.Group.init(fs, a);
        g.spawn(sleeper, .{ fs, 10 as u64, 1 as u32, &log }) catch |err| return err;
        g.spawn(sleeper, .{ fs, 90 as u64, 2 as u32, &log }) catch |err| return err;
        g.spawn(sleeper, .{ fs, 40 as u64, 3 as u32, &log }) catch |err| return err;
        g.wait();
    }
    const path = "evented_case.tmp";
    {
        const f = fs.open(path, .{ .read = true, .write = true, .create = true, .truncate = true }) catch |err| return err;
        var g = io.Group.init(fs, a);
        g.spawn(writer, .{ fs, f, 0 as u64, "hello " }) catch |err| { fs.close(f); return err; };
        g.spawn(writer, .{ fs, f, 6 as u64, "evented" }) catch |err| { fs.close(f); return err; };
        g.wait();
        fs.close(f);
    }
    const text = io.read_file(fs, a, path) catch |err| return err;
    fs.delete(path) catch |err| { mem.free(a, text); return err; };
    if (!ordered) { // 只查都醒了：三个排好
        for (0..2) |i| {
            for (0 .. 2 - i) |j| {
                if (log.order[j] > log.order[j + 1]) {
                    const t = log.order[j];
                    log.order[j] = log.order[j + 1];
                    log.order[j + 1] = t;
                }
            }
        }
    }
    io.print($"{name}: woke {log.order[0]} {log.order[1]} {log.order[2]} | file {text.len - 1} {text}\n");
    mem.free(a, text);
}

fn nap(fs: io.Io, count: *u32) void {
    fs.sleep(.from_ms(20)) catch return;
    count.* += 1;
}

fn many(fs: io.Io, a: mem.Allocator) anyerror!u32 {
    var count: u32 = 0;
    var g = io.Group.init(fs, a);
    for (0..1000) |_| (g.spawn(nap, .{ fs, &count }) catch |err| return err);
    g.wait();
    io.print($"many: {count}");
    return 7;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    exercise(io.blocking(), a, "blocking", false) catch |err| return err;

    var ev = io.Evented.init(a, .{ .stack_size = 128 * 1024 }) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        ev.run(exercise, .{ ev.io(), a, "evented", true }) catch |err| break :finish err;
        const r = ev.run(many, .{ ev.io(), a }) catch |err| break :finish err;
        io.print($" | result {r}\n");
        break :finish null;
    };
    ev.deinit();
    if (failed_with) |failure| return failure;
}
