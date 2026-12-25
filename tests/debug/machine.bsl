// 看机器那一层的调试（debug.py）：一行里几个调用挑着步入、寄存器、内存、反汇编。行号写在断言里，改了要跟着改
import std.io;

const Color = struct { r: u8, g: u8, b: u8 };

@inline(.never)
fn size(n: u32) u32 {
    return n * 2;
}

@inline(.never)
fn tint(n: u8) Color {
    return .{ .r = n, .g = n + 1, .b = n + 2 };
}

@inline(.never)
fn draw(n: u32, c: Color, name: []const u8) u32 {
    const total = n + c.r as u32 + name.len as u32;
    return total;
}

pub fn main() void {
    const name = "hello, basalt";
    var data = [_]u32{ 9, 2, 3, 4 };
    data[1] = 7;
    const got = draw(size(4), tint(7), name);
    io.println($"{got} {data[1]}");
}
