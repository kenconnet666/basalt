// 照会用的人写真程序撞出来的（2027-01-01）：推消息的小服务、键值库
import std.core.mem;
import std.core.collections.{Deque};

const Note = struct { text: []const u8 };

fn copy(a: mem.Allocator, n: *const Note) []u8 {
    return a.dupe(n.text); // #error(S012): write 'mem.dupe(a, T, n.text)'
}

fn walk(past: *const Deque(Note)) void {
    for *n in past.iter() { _ = n; } // #error(S016): a pointer to each ('for *x in') needs a slice or an array
}

pub fn main() void {
    const a = mem.c_allocator();
    const xs = mem.alloc_zeroed(a, u8, 4); // #error(S012): then 'xs.fill(0)'
    _ = .{ xs, copy(a, &.{ .text = "" }) };
    var d: Deque(Note) = .{};
    walk(&d);
}
