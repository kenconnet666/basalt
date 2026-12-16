// 通用分配器 debug 档的检查：放回时给的大小和分配时不在一档
// #exit: 101
// #output: panic: Gpa: freeing with a size from another size class than the allocation
import std.core.mem;
import std.heap;

pub fn main() anyerror!void {
    const a = heap.gpa();
    const p = mem.alloc(a, u8, 40) catch |err| return err;
    a.free(p.ptr, 400, 1);
}
