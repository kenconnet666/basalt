// 泛型的结构体写了 @derive：装的类型有 ==、哈希、先后，这个实例才有；没有的照样能用，别的照有（同 Rust 的 #[derive]）
// 原来整个类型编不过：EnumArray(Side, List(u32)) 只因为 List 比不了就造不出来
// #output: true true 3 2 | 2 1
import std.core.collections.{EnumArray, HashMap, List};
import std.core.mem;
import std.io;

const Side = enum { left, right };

@derive(.eq, .hash, .order)
const Pair(T: type) = struct { a: T, b: T };

pub fn main() void {
    const a = mem.c_allocator();
    var queues = EnumArray(Side, List(u32)).filled(.init(a));
    defer for *q in &queues.items { q.deinit(); };
    for k in [0 as u32 .. 5) { queues[if (k % 2 == 0) .left else .right].push(k); }
    var seen = HashMap(Pair(u32), u32){};
    defer seen.deinit(a);
    seen.put(a, .{ .a = 1, .b = 2 }, 1);
    const p = Pair(List(u32)){ .a = .init(a), .b = .init(a) };
    const same = EnumArray(Side, u32).init(.{ .left = 1, .right = 2 }) == .init(.{ .left = 1, .right = 2 });
    io.println(
        $"{same} {Pair(u32){ .a = 1, .b = 2 } == .{ .a = 1, .b = 2 }} {queues[.left].items.len} {queues[.right].items.len} | {seen.len() + 1} {p.a.items.len + 1}"
    );
}
