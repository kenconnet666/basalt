// 第 83 份：拼几段不是文字的（Zig 的 mem.concat）
import std.heap;
import std.core.mem;
import std.core.time.{DateTime};
import std.io;

const Point = struct { x: i32, y: i32 };

fn path(a: mem.Allocator, x: []const Point, y: []const Point) []Point {
    return mem.concat(a, Point, &.{ x, y }); // #error(S012): it's written '[_][]const Point{ x, y }.concat(a)'
}

fn hour(mask: u32, minute: u32) bool {
    return mask >> (minute / 60 as u5) & 1 == 1; // #error(S002): 'as' binds tighter than '/': write '(minute / 60) as u5'
}

fn sooner(a: DateTime, b: DateTime) DateTime {
    return #min(a, b); // #error(S002): '#min' takes numbers, found DateTime: write 'if (b < a) b else a'
}

fn until(fs: io.Io, e: *io.Event) !void {
    _ = try e.wait_within(fs, .from_ms(5)); // #error(S012): Event has no method 'wait_within'; did you mean 'wait_timeout'?
}

pub fn main() void {
    _ = .{ sooner, until };
    _ = hour(1, 2);
    const a = heap.gpa();
    const one = [_]Point{ .{ .x = 1, .y = 2 } };
    const both = path(a, &one, &one);
    defer mem.free(a, both);
}
