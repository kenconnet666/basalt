// 几个线程、几个进程一起打，一行还是一行：print、eprint 都是攒好一次写出去的；洞里又打一行的，里面那行先出去
// #not: wasm32, runner（没有子进程）
// #output: inner
// #output: outer 7
// #output: 0 broken of 2400
import std.core.mem;
import std.io;
import std.io.process;
import std.thread;

fn noisy() u32 {
    io.println("inner");
    return 7;
}

fn shout(who: usize) void {
    for i in [0..200) {
        io.eprintln($"<err {who} line {i} {who * 1000 + i} end>");
        io.println($"<out {who} line {i} {who * 1000 + i} end>");
    }
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) {
        var all: [6]thread.Thread(void) = undefined;
        for *t, i in &all, [0..) { t.* = try thread.spawn(a, .{}, shout, .{i}); }
        for *t in &all { t.join(); }
        return;
    }
    io.println($"outer {noisy()}");
    var r = try process.run(io.blocking(), a, .{ .argv = &.{ args.list[0], "inner" } });
    defer r.deinit(a);
    var broken: usize = 0;
    var many: usize = 0;
    for text in [_][]const u8{ r.stdout, r.stderr } {
        for line in text.lines() {
            many += 1;
            if (!line.starts_with("<") or !line.ends_with(" end>") or line[1..].contains("<")) broken += 1;
        }
    }
    io.println($"{broken} broken of {many}");
}
