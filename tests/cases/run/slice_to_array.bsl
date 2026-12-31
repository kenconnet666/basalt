// 长度编译期就知道的切片 .* 拷成数组：头上几个、从 i 起几个、可写的（改拷贝不动原来的）、编译期；越界照常停
// #release
// #output: BSLT 3 4 5 | 9 4 | 6
// #output: 7 8
import std.io;

fn head(comptime s: []const u8) [2]u8 { return s[0..2].*; }

fn made(n: i32) [4]i32 { return .{ n, n + 1, n + 2, n + 3 }; }

const two = comptime head("hi!");

pub fn main() void {
    const bytes: []const u8 = "BSLT....";
    const magic: [4]u8 = bytes[0..4].*;
    const xs = [_]i32{ 1, 2, 3, 4, 5, 6 };
    var i: usize = 2;
    _ = &i;
    var part = xs[i..][0..3].*;
    io.print($"{magic[0..]} {part[0]} {part[1]} {part[2]} | ");
    part[0] = 9;
    io.println($"{part[0]} {xs[3]} | {xs[^1]}");
    const mid: [2]i32 = made(6)[1..3].*; // 调用给回来的数组也能切
    io.println($"{mid[0]} {mid[1]}");
    if (two[0] != 'h' or two[1] != 'i') #panic("comptime");
}
