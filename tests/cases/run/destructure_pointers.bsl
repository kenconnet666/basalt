// 解构里名字前面写 *：指着原来那个字段、元素的指针
// #exit: 0
// #output: 1 -> 3, 2 -> 5
// #output: 10 2 7
// #output: 11 22
// #output: 5 1
import std.io;
import std.heap;
import std.core.collections.{ArrayHashMap};

const Stat = struct {
    n: u32 = 0,
    fn up(self: *Stat, by: u32) void { self.n += by; }
};
const Box = struct { at: struct { x: i32, y: i32 }, tag: u8 };

fn first(p: *Box) *i32 {
    const .{ .at = .{ .x = *x, .y }, .tag } = p;
    _ = y;
    _ = tag;
    return x;
}

pub fn main() void {
    const a = heap.gpa();
    var m: ArrayHashMap(u32, Stat) = .{};
    defer m.deinit(a);
    m.put(a, 1, .{ .n = 2 });
    m.put(a, 2, .{ .n = 4 });
    for .{ .key = k, .value = *s } in m { _ = k; s.up(1); }
    io.println($"1 -> {m.get(1).!.n}, 2 -> {m.get(2).!.n}");

    var box = Box{ .at = .{ .x = 1, .y = 2 }, .tag = 7 };
    first(&box).* = 10;
    io.println($"{box.at.x} {box.at.y} {box.tag}");

    var pairs = [_]struct { l: i32, r: i32 }{ .{ .l = 10, .r = 20 } };
    for .{ .l = *l, .r = *r } in pairs { l.* += 1; r.* += 2; }
    io.println($"{pairs[0].l} {pairs[0].r}");

    var xy = [2]i32{ 4, 1 };
    var .{ *x, y } = xy;
    x.* += 1;
    y += 100; // 拷贝
    _ = y;
    io.println($"{xy[0]} {xy[1]}");
}
