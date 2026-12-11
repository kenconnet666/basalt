// 通用分配器 debug 档的检查：放回时给的大小和分配时不在一档
// #exit: 101
// #output: panic: Gpa: freeing with a size from another size class than the allocation
import std.core.mem;

pub fn main() !void {
    const a = mem.gpa();
    const p = try mem.alloc(a, u8, 40);
    a.free(p.ptr, 400, 1);
}
