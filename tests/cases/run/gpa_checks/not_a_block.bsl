// 通用分配器 debug 档的检查：放回的指针不是分出去的块的开头
// #exit: 101
// #output: panic: Gpa: freeing a pointer that isn't the start of a block it handed out
import std.core.mem;
import std.heap;

pub fn main() anyerror!void {
    const a = heap.gpa();
    const p = mem.alloc(a, u8, 40) catch |err| return err;
    a.free(p.ptr + 8, 32, 1);
}
