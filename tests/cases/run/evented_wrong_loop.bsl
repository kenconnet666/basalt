// #exit: 101
// #output: panic: io.Evented: this Io belongs to another event loop
// #not: wasm32（没有事件循环）
// 拿一个没在跑的循环建东西、交给另一个循环上的协程等：以前整个循环停住、什么都不说，现在当场停下来
import std.core.mem;
import std.io;

fn waits(mine: io.Io, a: mem.Allocator) !void {
    var q = io.Queue(u32).init(a, 4);
    defer q.deinit(a);
    _ = q.get(mine);
}

pub fn main() !void {
    const a = mem.c_allocator();
    var idle = try io.Evented.init(a, .{});
    defer idle.deinit();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(waits, .{ idle.io(), a });
}
