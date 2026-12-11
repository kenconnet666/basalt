// 插值字符串的编译期检查（syntax.md 第 15 节）：格式写错、洞的类型写不了报在洞上；fmt.Interp 只能交给 inline fn
import std.core.io;
import std.core.fmt;

const P = struct { x: i32 };

fn takes(s: fmt.Interp) void { // #error(S002): a parameter of type fmt.Interp needs an 'inline fn'
    _ = s;
}

fn uses() void {
    const p = P{ .x = 1 };
    const f: f32 = 1.5;
    io.print($"{p}"); // #error(S002): can't format P in a string
    io.print($"{f:x}"); // #error(S002): 'x' formats integers and bytes ([]const u8, [N]u8), this is f32
    io.print($"{f:zz}"); // #error(S002): bad format 'zz'
    io.print($"{f:.}"); // #error(S002): bad format '.'
    const n: u32 = 1;
    io.print(n); // #error(S002): this takes a string or an interpolated string, found u32
    _ = #write(n, $"x"); // #error(S002): #write writes into an interface value or a pointer
}

pub fn main() void {
    uses();
}
