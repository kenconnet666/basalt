// 新手的小游戏里会撞到的：向量夹在两个值之间、as 的结合次序、数组当文字、忘了 $ 的函数调用和常量、照构造函数写向量
import std.core.num;
import std.io;

const Vec2 = #Vector(2, f32);
const Color = enum { red, green, blue };
const rows = 12;

fn fastest(xs: []const f32) f32 {
    var best: f32 = 0;
    for x in xs { best = #max(best, x); }
    return best;
}

pub fn main() void {
    const p = Vec2(3, 4.5); // #error(S011): 'Vec2' is a type; initialize it with 'Vec2{ 3, 4.5 }'
    var q = Vec2{ 3, 50 };
    q = num.clamp(q, 0, .{ 40, 12 }); // #error(S002): expected #Vector(2, f32), found integer literal (the same in every lane is '#splat(0)')
    q = num.clamp(q, #splat(0), .{ 40, 12 });
    const i: u32 = 7;
    const c = i % 3 as Color; // #error(S002): 'as' binds tighter than '%': write '(i % 3) as Color'
    const x = @intFromFloat(usize, q.x); // #error(S001): '@intFromFloat(x)' is written 'x as T' here
    const line = #splat([40]u8, ' ');
    io.println(line); // #error(S002): this takes a string or an interpolated string, found [40]u8: as text it's a slice of it, 'line[0..]'
    io.print("\x1b[{rows}A"); // #error(S118): this text has '{rows}' in it, and 'rows' is a constant here
    io.println("fastest {fastest(&.{ 1, 2 })}"); // #error(S118): this text has '{fastest(&.{ 1, 2 })}' in it, and 'fastest' is a function here
    io.println("{nobody(1)} {fastest} {rows()}"); // 不是：没有这个名字、没有调它、常量不能调
    var grid = nowhere(); // #error(S001): unknown function 'nowhere'
    grid[1] = switch (Color.red) { .red => 'o', else => '*' }; // 左边报过错了：不再说右边没有类型
    _ = .{ p, c, x, grid };
}
