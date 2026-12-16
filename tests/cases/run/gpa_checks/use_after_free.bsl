// 通用分配器 debug 档的检查：放回以后又写，同一档再分配时查出来
// #exit: 101
// #output: panic: Gpa: a block was written after it was freed (use after free)
import std.core.mem;
import std.heap;

pub fn main() anyerror!void {
    const a = heap.gpa();
    const p = try mem.alloc(a, u8, 40);
    mem.free(a, p);
    p[20] = 7;
    _ = try mem.alloc(a, u8, 40);
}
