// a ++ b：两个数组几个元素是编译时定的，值跑起来才知道也能接（栈上一个，不分配）；.{ … } 照另一边装的什么落；编译期算的函数里也行
// #output: 1 2 7 8 9 | 5 | 3 4 0 | ab!x | 12 11 | 27 | 6 | 40 41 | 1 2 3 | 3 1 2
import std.io;

const P = struct { x: i32, name: []const u8 = "" };

fn two(a: u32) [2]u32 { return .{ a, a + 1 }; }

fn total(xs: []const u32) u32 {
    var n: u32 = 0;
    for x in xs { n += x; }
    return n;
}

fn built(k: u32) [4]u32 { return two(k) ++ [_]u32{ 0, 1 }; }

fn try_total(xs: []const u32) void { io.print($" | {total(xs)}"); }

pub fn main() void {
    const head = two(1);
    const rest = [_]u32{ 7, 8, 9 };
    const all = head ++ rest;
    for x in all { io.print($"{x} "); }
    io.print($"| {all.len} |");
    for x in two(3) ++ .{0} { io.print($" {x}"); }
    var c = [1]u8{ '!' };
    c[0] = '!';
    const text = "ab".* ++ c ++ .{ 'x' };
    io.print($" | {text[0..]} | {total(&(two(1) ++ two(4)))} {(two(3) ++ rest ++ rest)[5] + 4}");
    const ps = [_]P{ .{ .x = 1 }, .{ .x = 2 } } ++ .{ .{ .x = 3, .name = "c" } };
    var n: i32 = 0;
    for p in ps { n += p.x; }
    const early = comptime built(40);
    const known = [_]u8{ 1, 2 } ++ .{3};
    try_total(&(head ++ rest)); // 两边都是变量，拼出来的照样能取地址
    var t = [_]u8{ 1, 2, 3 }; // 自己的几段换个次序：读的是原来的
    t = [_]u8{t[2]} ++ [_]u8{ t[0], t[1] };
    io.println($" | {n} | {early[0]} {early[1]} | {known[0]} {known[1]} {known[2]} | {t[0]} {t[1]} {t[2]}");
}
