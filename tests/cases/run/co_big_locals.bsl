// 事件循环里的协程跑的是平常的代码：栈上放几百 KB 的缓冲区够用（以前 256 KB，两个 64 KB 的缓冲加上打开一个文件就崩）
// #not: 32bit, wasm32
import std.core.mem;
import std.io;

fn handle(fs: io.Io, done: *u32, depth: u32) void {
    var room: [300 << 10]u8 = undefined;
    room.fill(depth as u8);
    fs.sleep(.from_ms(1)) catch {}; // 让出去：几个协程的栈同时用着
    var sum: u32 = 0;
    for x in room { sum += x; }
    if (sum == depth * room.len as u32) done.* += 1;
}

fn exercise(fs: io.Io, done: *u32) void {
    for _ in [0..3) { // 用完还回来的再用
        var g = io.Group.init(fs, mem.c_allocator());
        defer g.deinit();
        for i in [1 as u32 .. 9) { g.spawn(handle, .{ fs, done, i }) catch return; }
        g.wait();
    }
}

pub fn main() !void {
    var ev = try io.Evented.init(mem.c_allocator(), .{});
    defer ev.deinit();
    var done: u32 = 0;
    ev.run(exercise, .{ ev.io(), &done });
    try io.stdout().print($"{done}\n"); // #output: 24
}
