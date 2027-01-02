// 通用分配器 debug 档的检查：同一块放两次
// #exit: 101
// #output: panic: Gpa: block freed twice
import std.core.mem;
import std.heap;

@allow(.freed) pub fn main() !void {
    const a = heap.gpa();
    const p = mem.alloc(a, u8, 40);
    mem.free(a, p);
    mem.free(a, p);
}
