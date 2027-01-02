// 泛型的类型实参写在用它的后面，又从别的文件先用到：里面按值放着它的数组，要等它解析完才问得出多大
// #output: dead | abc | 3 | large
import std.io;
import std.core.mem;
import .store.{Store};

pub fn main() void {
    const a = mem.c_allocator();
    var s = Store{};
    defer s.memory.deinit(a);
    defer s.kinds.deinit(a);
    s.memory.put(a, 1, .dead);
    s.memory.put(a, 2, .{ .live = "abc" });
    s.memory.put(a, 3, .{ .both = .{ .{ .kind = .small, .n = 1 }, .{ .kind = .large, .n = 2 } } });
    s.kinds.put(a, 7, .large);
    for _, c, i in s.memory, [0..) {
        if (i != 0) io.print(" | ");
        switch (c) {
            .dead => io.print("dead"),
            .live => |t| io.print(t),
            .both => |r| io.print($"{r[0].n + r[1].n}"),
        }
    }
    io.println($" | {s.kinds.get(7).!}");
}
