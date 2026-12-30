// 写一个定时任务程序撞到的：限时写错地方、别的叫法的时长、现在几秒、取余
import std.core.collections.{RawList};
import std.core.mem;
import std.core.time;
import std.io;
import std.io.process;

fn f(a: mem.Allocator, n: i64) !void {
    var r = try process.run(io.blocking(), a, .{ .argv = &.{"x"}, .timeout = .from_secs(5) }); // #error(S012): it goes after the command: 'process.run(io, a, cmd, .{ .timeout
    r.deinit(a);
    r = try process.run(io.blocking(), a, .{ .argv = &.{"x"} }, .{ .timeout = .from_mins(5) }); // #error(S012): did you mean 'from_minutes'?
    r.deinit(a);
    _ = time.unix(); // #error(S012): 'time.DateTime.now_utc().to_unix()' the seconds since 1970
    _ = n.modulo(60); // #error(S012): 'a.wrap(b)' is in [0, b), for floats too
}

fn g(name: []const u8, n: u32) void {
    var xs = [_]u32{ 3, 1 };
    xs[0..].sort_by_cached_key(|x| => x.*); // #error(S012): say which of two comes first, 'xs.sort_by(|x, y| => x.date < y.date)'
    var out: RawList(u8) = .{};
    defer out.deinit(mem.c_allocator());
    _ = out.writer(); // #error(S012): it doesn't keep an allocator, and writing needs one
    io.println($"{name:,}"); // #error(S002): ',' puts the digits of a decimal number in threes (1,234,567), this is []const u8
    io.println($"{n:,x}"); // #error(S002): it doesn't go with 'x', 'b', 'o' or 'c'
}

pub fn main() !void { g("x", 1); try f(mem.c_allocator(), 3); }
