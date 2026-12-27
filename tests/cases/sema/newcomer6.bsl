// 照别的语言的习惯写的：分配器上带类型的分配、打开文件
import std.io;
import std.core.mem;

pub fn main() !void {
    const a = mem.c_allocator();
    const xs = a.alloc(u32, 4); // #error(S010): 'Allocator.alloc' doesn't take a type; with types it's a function of that module: 'mem.alloc(a, u32, 4)'
    _ = xs;
    const f = try io.create("x.txt"); // #error(S012): a file is opened by an Io: 'io.blocking().open(path, .{})' to read
    _ = f;
}
