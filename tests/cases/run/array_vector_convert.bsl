// 数组和向量之间转，元素的类型也一起换：[4]u8 as #Vector(4, f32)，和反过来（以前要先换成 #Vector(4, u8)）
// #output: [0.5, 1, 0, 0.25] [127, 254, 0, 63] [1, 2, 3]
import std.io;

fn unit(px: [4]u8) #Vector(4, f32) { return px as #Vector(4, f32) / #splat(#Vector(4, f32), 256.0); }

pub fn main() void {
    const v = unit(.{ 128, 255, 0, 64 });
    const round = #round(v * #splat(#Vector(4, f32), 4.0)) / #splat(#Vector(4, f32), 4.0);
    const back = (v * #splat(#Vector(4, f32), 255.0)) as [4]u8;
    const wide = [3]i8{ 1, 2, 3 } as #Vector(3, i64);
    io.println($"{round} {back:?} {wide}");
}
