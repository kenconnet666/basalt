// for 的头里能直接写写明类型的数组字面量：数组类型后面的 { 不会是循环体。光一个名字后面的 { 还是循环体
// #output: a b 1 2 3 4 n
import std.io;

const P = struct { x: i32 };

pub fn main() void {
    for d in [_][]const u8{ "a", "b" } { io.print($"{d} "); }
    for d, i in [2]u32{ 1, 2 }, [0..) { io.print($"{d + i as u32 - i as u32} "); }
    for q in [_]P{ .{ .x = 3 }, .{ .x = 4 } } { io.print($"{q.x} "); }
    const names = [_][]const u8{"n"};
    for n in names { io.println(n); }
}
