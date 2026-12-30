// 照新手的写法写一个小 Redis 撞出来的提示（2026-12-29）：说清这里怎么写
import std.core.io;
import std.core.math;
import std.core.mem;
import std.io as sys;

fn command(a: mem.Allocator, r: io.Reader) !void {
    const line = try r.read_line(a); // #error(S012): a line, or a byte at a time, is read through a buffer of your own
    _ = line;
}

fn put(w: *io.Writer) !void { // Zig 的写法
    try w.write("x");
}

fn send(out: io.Writer) !void {
    try put(out); // #error(S002): Writer is a pointer and a method table already: take it as it is, 'Writer' and not '*Writer'
}

fn total(a: i64, b: i64) !i64 {
    return math.add(a, b); // #error(S012): '#checked_add(a, b)' ('#checked_sub', '#checked_mul') is null when it doesn't fit
}

fn words(a: mem.Allocator, line: []const u8) []const []const u8 {
    return line.split(" ").to_slice(a); // #error(S012): a chain starts from 'seq.of(it)'
}

pub fn main() void {
    var loop = sys.Loop.init(); // #error(S012): 'try io.run(|fs| => …)' starts an event loop and runs this in it
    _ = &loop;
    send(sys.stdout()) catch {};
    command(mem.c_allocator(), sys.stdin()) catch {};
    _ = total(1, 2) catch 0;
    _ = words(mem.c_allocator(), "a b");
}
