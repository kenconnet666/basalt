// 第 83 份：拼几段不是文字的（Zig 的 mem.concat）
import std.heap;
import std.core.mem;

const Point = struct { x: i32, y: i32 };

fn path(a: mem.Allocator, x: []const Point, y: []const Point) []Point {
    return mem.concat(a, Point, &.{ x, y }); // #error(S012): it's written '[_][]const Point{ x, y }.concat(a)'
}

fn hour(mask: u32, minute: u32) bool {
    return mask >> (minute / 60 as u5) & 1 == 1; // #error(S002): 'as' binds tighter than '/': write '(minute / 60) as u5'
}

pub fn main() void {
    _ = hour(1, 2);
    const a = heap.gpa();
    const one = [_]Point{ .{ .x = 1, .y = 2 } };
    const both = path(a, &one, &one);
    defer mem.free(a, both);
}
