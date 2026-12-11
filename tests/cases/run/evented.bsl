// 事件版 Io（io.Evented，std.md 第 3.3 节）：同一段收 Io 的代码跑在阻塞版和事件版上；io.Group 起几个并发的、wait 等全部做完；
// 事件版里 sleep 是计时器（按到期的先后叫醒，和起的先后无关）、文件读写交给 IOCP / io_uring、Group.wait 等的是 futex；
// 很多协程同时睡；run 的返回值
// #output: blocking: woke 1 3 2 | file 12 hello evented
// #output: evented: woke 1 3 2 | file 12 hello evented
// #output: many: 1000 | result 7
import std.core.io;
import std.core.mem;

const Log = struct {
    order: [8]u32 = undefined,
    n: u32 = 0,
};

fn sleeper(fs: io.Io, ms: u64, id: u32, log: *Log) void {
    fs.sleep(.from_ms(ms)) catch return;
    log.order[log.n] = id;
    log.n += 1;
}

// 两个并发的写同一个文件的不同段，再整个读回来
fn writer(fs: io.Io, f: io.File, at: u64, text: []const u8) void {
    var done: usize = 0;
    while (done < text.len) done += fs.write_at(f, text[done..], at + done) catch unreachable;
}

fn exercise(fs: io.Io, a: mem.Allocator, name: []const u8) !void {
    var log = Log{};
    {
        var g = io.Group.init(fs, a);
        try g.spawn(sleeper, .{ fs, 10 as u64, 1 as u32, &log });
        try g.spawn(sleeper, .{ fs, 90 as u64, 2 as u32, &log });
        try g.spawn(sleeper, .{ fs, 40 as u64, 3 as u32, &log });
        g.wait();
    }
    const path = "evented_case.tmp";
    {
        const f = try fs.open(path, .{ .read = true, .write = true, .create = true, .truncate = true });
        defer fs.close(f);
        var g = io.Group.init(fs, a);
        try g.spawn(writer, .{ fs, f, 0 as u64, "hello " });
        try g.spawn(writer, .{ fs, f, 6 as u64, "evented" });
        g.wait();
    }
    const text = try io.read_file(fs, a, path);
    defer mem.free(a, text);
    try fs.delete(path);
    io.print($"{name}: woke {log.order[0]} {log.order[1]} {log.order[2]} | file {text.len - 1} {text}\n");
}

fn nap(fs: io.Io, count: *u32) void {
    fs.sleep(.from_ms(20)) catch return;
    count.* += 1;
}

fn many(fs: io.Io, a: mem.Allocator) !u32 {
    var count: u32 = 0;
    var g = io.Group.init(fs, a);
    for (0..1000) |_| try g.spawn(nap, .{ fs, &count });
    g.wait();
    io.print($"many: {count}");
    return 7;
}

pub fn main() !void {
    const a = mem.c_allocator();
    try exercise(io.blocking(), a, "blocking");

    var ev = try io.Evented.init(a, .{ .stack_size = 128 * 1024 });
    defer ev.deinit();
    try ev.run(exercise, .{ ev.io(), a, "evented" });
    const r = try ev.run(many, .{ ev.io(), a });
    io.print($" | result {r}\n");
}
