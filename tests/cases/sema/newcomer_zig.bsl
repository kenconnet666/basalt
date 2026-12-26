// 照 Zig 写的一个程序（2026-12-26 写缓存、最短路、线程池时自己撞上的）：都说得出这里怎么写，后面照常查；能确定的 basalt fix 都改得掉
import std.io;
import std.core.mem;
import std.core.collections.{HashMap, PriorityQueue};
import std.thread;

fn find(m: *const HashMap(u32, u32), k: u32) !u32 {
    return m.get(k) ?? error.missing; // #error(S002): an error isn't a value to use instead: to fail here, return it — '?? return error.missing'
}

fn first_big(m: HashMap(u32, u32)) u32 {
    if (m.count() == 0) return 0; // #error(S011): 'count' is a field (usize), not a method: read it without the '()'
    for k, v in m { if (v > 9) return k; } // #error(S010): 'for .{ .key = k, .value = v } in m'
    return std.math.max_int(u32); // #error(S001): 'num.max_of(T)'
}

const Dot = struct {
    x: i32,

    pub fn format(self: Dot, w: $W) !void {
        try w.print($"({self.x})");
    }
};

pub fn main() void {
    const a = mem.c_allocator();
    const p = a.create(u32); // #error(S012): 'mem.create' is a function, not a method
    a.free(p); // #error(S010): the function 'mem.free' of that module is likely what's meant
    var threads: [2]thread.Thread = undefined; // #error(S026): give its parameters, 'Thread(R)'
    _ = &threads;
    var q = PriorityQueue(u32).init(|x, y| => x < y); // #error(S002): these are pointers; compare what they point at, 'a.* < b.*'
    defer q.deinit(); // #error(S010): its parameters are (a)
    while (q.missing()) |x| { // #error(S012): has no method 'missing'
        _ = x;
    }
    const xs = [_]f64{ 1.5, 2.5 };
    io.println($"{xs.max():.1}"); // #error(S002): it may be null, take the value out first ('x ?? 0')
    io.println($"{"abc".index_of("c")}"); // #error(S002): it may be null, so say what to show then
    io.println($"{Dot{ .x = 1 }}"); // #error(S002): its 'format' takes any type of writer; it's 'w: io.Writer'
    io.println("后面的走得到：条件报过错的循环不当成出不去"); // 不报 S104
}
