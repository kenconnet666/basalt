// Zig 的写法：内建函数、闭区间的分支、重复数组，各说这里怎么写
import std.io;

const Color = enum { red, green };

fn builtins(x: u32, c: Color, xs: []u8) usize {
    const a = @as(u8, 3); // #error(S001): '@as(T, x)' is written 'x as T' here (debug builds check that the value fits)
    const n = @sizeOf(u32); // #error(P001): '@sizeOf(…)' is written '#size_of(…)' here
    const name = @tagName(c); // #error(P001): '@tagName(…)' is written '#tag_name(…)' here
    const T = @TypeOf(x); // #error(P001): '@TypeOf(…)' is written '#TypeOf(…)' here
    const low: u8 = @truncate(x); // #error(S001): '@truncate(x)' is written '#trunc(T, x)' here
    @memset(xs, 0); // #error(P001): '@memset(…)' is written 'xs.fill(value)' here
    @memcpy(xs, xs); // #error(P001): '@memcpy(…)' is written 'mem.copy(to, from)' here
    if (x == 9) @panic("nine"); // #error(P001): '@panic(…)' is written '#panic(…)' here
    _ = .{ a, name, low, #size_of(T) };
    return n;
}

const Node = struct {
    next: ?*@This() = null, // #error(P001): '@This()' is written 'Self' here
};

fn sorts(x: u32) u32 {
    return switch (x) {
        1...3 => 1, // #error(P001): write a closed interval as 'in [lo..hi]'
        else => 0,
    };
}

pub fn main() void {
    const zeros = [_]u8{0} ** 4; // #error(S012): nothing repeats an array here: the same value everywhere is '#zero([4]u8)'
    _ = [_]f32{1.5} ** 8; // #error(S012): nothing repeats an array here: the same value everywhere is '#splat([8]f32, 1.5)'
    _ = [_]u8{ 1, 2 } ** 4; // #error(S012): a pattern goes in with a loop
    io.println($"{sorts(2)} {zeros.len}");
}
