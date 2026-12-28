// xs.reversed()：从最后一个往前给，不分配；要下标并排写第二个序列；空的一个也没有
// #output: c b a
// #output: 0:c 1:b 2:a
// #output: 3 2 1 none

import std.core.collections.{List};
import std.core.mem;
import std.io;

pub fn main() void {
    const names = [_][]const u8{ "a", "b", "c" };
    for s, i in names.reversed(), [0..) { io.print($"{s}{if (i == 2) "\n" else " "}"); }
    for s, i in names.reversed(), [0..) { io.print($"{i}:{s}{if (i == 2) "\n" else " "}"); }
    var xs = List(i32).init(mem.c_allocator());
    defer xs.deinit();
    for x in xs.items.reversed() { io.print($"{x} "); }
    xs.append_slice(&.{ 1, 2, 3 });
    for x in xs.items.reversed() { io.print($"{x} "); }
    io.println("none");
}
