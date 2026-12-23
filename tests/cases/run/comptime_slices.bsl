// 全局的初值写了 comptime：里面的 &.{ … } 的元素也能调函数
// #output: a [Item{ .n = 2, .more = [] }, Item{ .n = 4, .more = [] }]
// #output: b [Item{ .n = 6, .more = [8, 9] }]
// #output: [10, 12]
import std.io;

const Set = struct { name: []const u8, xs: []const Item };
const Item = struct { n: i32, more: []const i32 = &.{} };

fn twice(n: i32) i32 {
    return n * 2;
}

const sets = comptime [_]Set{
    .{ .name = "a", .xs = &.{ .{ .n = twice(1) }, .{ .n = 4 } } },
    .{ .name = "b", .xs = &.{.{ .n = twice(3), .more = &.{ twice(4), 9 } }} }
};
const flat: []const i32 = comptime &.{ twice(5), twice(6) };

pub fn main() void {
    for s in sets { io.println($"{s.name} {s.xs:?}"); }
    io.println($"{flat:?}");
}
