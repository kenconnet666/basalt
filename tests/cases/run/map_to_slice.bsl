// HashMap、Set 抄成切片：排序、交出去
// #output: the 3
// #output: a 2
// #output: 1 2 5
import std.io;
import std.core.mem;
import std.core.collections.{HashMap, Set};

pub fn main() void {
    const a = mem.c_allocator();
    var counts: HashMap([]const u8, u32) = .{};
    defer counts.deinit(a);
    var words = "the cat the dog a the a".split(" ");
    while (words.next()) |w| { counts.get_or_put(a, w, 0).* += 1; }
    const all = counts.to_slice(a);
    defer mem.free(a, all);
    all.sort_by(|x, y| => x.value > y.value);
    for e in all[0..2] { io.println($"{e.key} {e.value}"); }
    var seen: Set(i32) = .{};
    defer seen.deinit(a);
    for x in [_]i32{ 5, 1, 2, 1, 5 } { seen.put(a, x); }
    const xs = seen.to_slice(a);
    defer mem.free(a, xs);
    xs.sort();
    io.println($"{xs[0]} {xs[1]} {xs[2]}");
}
