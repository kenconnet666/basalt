// 元组的类型 .{ A, B }：参数、可选的结果、字段、类型实参；?struct { … } 就地写的结果；if 的一支是 &.{}
// #output: 3 7 none
// #output: 5 x
// #output: 2 9
// #output: 0 2
import std.io;
import std.core.mem;
import std.core.collections.{RawList};

fn split(x: i32) ?.{ i32, u8 } {
    return if (x > 0) .{ x, 7 } else null;
}

fn sum(p: .{ i32, i32 }) i32 {
    return p.0 + p.1;
}

const Entry = struct { key: .{ u32, []const u8 } };

fn found(x: i32) ?struct { at: i32, exact: bool } {
    return if (x > 0) .{ .at = x, .exact = true } else null;
}

fn checked(x: i32) !struct { v: i32 } {
    return if (x > 0) .{ .v = x } else error.bad;
}

fn count(xs: ?[]const u8) usize {
    const all = if (xs == null) &.{} else xs;
    return all.len;
}

pub fn main() !void {
    if (split(3)) |.{ a, b }| io.print($"{a} {b} ");
    io.println(if (split(-1) == null) "none" else "some");
    const e = Entry{ .key = .{ 5, "x" } };
    io.println($"{e.key.0} {e.key.1}");
    var xs: RawList(.{ i32, i32 }) = .{};
    defer xs.deinit(mem.c_allocator());
    xs.push(mem.c_allocator(), .{ 4, 5 });
    io.println($"{found(2).!.at} {sum(xs.items[0])}");
    io.println($"{count(null)} {(try checked(2)).v}");
}
