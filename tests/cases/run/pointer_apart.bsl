// #output: 5 5 0
// #output: 3
// #output: 2 of 12 bytes
// 两个 [*]T 相减：隔几个元素；只差 const 的也行
import std.io;

const Big = struct { a: u32, b: u32, c: u8 };

fn length(s: [*:0]const u8) usize {
    var end: [*]const u8 = s;
    while (end[0] != 0) end += 1;
    return end - (s as [*]const u8);
}

pub fn main() void {
    var xs = [_]u32{ 1, 2, 3, 4, 5, 6, 7 };
    const start: [*]u32 = &xs;
    const end = start + 5;
    const fixed: [*]const u32 = start;
    io.println($"{end - start} {end - fixed} {start - fixed}");
    io.println($"{length("abc")}");
    var bigs = #splat([4]Big, .{ .a = 1, .b = 2, .c = 3 });
    const p: [*]Big = &bigs;
    io.println($"{(p + 3) - (p + 1)} of {#size_of(Big)} bytes");
}
