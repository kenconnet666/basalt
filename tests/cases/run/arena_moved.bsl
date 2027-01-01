// 区跟着外面的结构体搬走、放掉以后，还拿着原来 allocator() 给的那个要内存：调试版当场说，不去改别人的内存（std.core.mem.Arena）
// #exit: 101
// #output: panic: there's no mem.Arena here any more
import std.core.mem;

const Page = struct { name: []const u8, arena: mem.Arena };

pub fn main() void {
    const a = mem.c_allocator();
    const p = mem.new(a, Page{ .name = "one", .arena = .init(a) });
    const kept = p.arena.allocator();
    const moved = p.*; // 搬走一份，原来那块留给别人用
    _ = moved;
    mem.set((p as [*]u8)[0..#size_of(Page)], 0x55);
    _ = mem.alloc(kept, u32, 4);
}
