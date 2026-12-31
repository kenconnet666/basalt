// 第 83 份：拼几段不是文字的（Zig 的 mem.concat）
import std.heap;
import std.core.mem;
import std.core.time.{DateTime};
import std.crypto.{Sha256};
import std.io;
import std.thread.tasks;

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

fn digest(a: mem.Allocator, data: []const u8) []const u8 {
    return Sha256.hash(data).hexdigest(a); // #error(S012): bytes are written in hex with ':x'
}

fn pool() !*tasks.Pool { return tasks.default_pool(); } // #error(S012): a pool is made once and handed to what runs on it

fn who(r: io.Address) void {
    io.println($"{r.ip}"); // #error(S002): all of 'r' prints itself, '{r}'
}

fn other(r: io.IpAddr) void { _ = r; } // #error(S012): did you mean 'Address'?

pub fn main() void {
    _ = .{ who, other };
    _ = .{ digest, pool };
    _ = .{ sooner, until };
    _ = hour(1, 2);
    const a = heap.gpa();
    const one = [_]Point{ .{ .x = 1, .y = 2 } };
    const both = path(a, &one, &one);
    defer mem.free(a, both);
}

fn full_name(a: mem.Allocator, dir: []const u8) []const u8 {
    return mem.concat(a, dir, "/x{1}.txt"); // #error(S012): it's written 'fmt.alloc_print(a, $"{dir}/x{{1}}.txt")'
}
