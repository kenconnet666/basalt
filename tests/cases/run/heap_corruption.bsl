// 堆损坏（这里是放了两次）：Windows 自己发现时默认一声不吭就结束进程，运行时截下来，说是什么、在哪（std/diag/runtime/crash.bsl）
// #only: windows
// #exit: 102
// #output: crash: heap corruption
// #output: stack trace:
// #output: heap_corruption.twice
import std.core.mem;
import std.io;

fn twice(a: mem.Allocator) void {
    var kept: [40][*]u8 = undefined;
    for *p in &kept { p.* = a.alloc(200, 8).!; }
    for k in [0..3) { a.free(kept[k * 7], 200, 8); a.free(kept[k * 7], 200, 8); }
}

pub fn main() void {
    twice(mem.c_allocator());
    io.println("survived");
}
