// 向量的分量（syntax.md 第 6.2 节，同 HLSL / GLSL）：v.x 是那个分量（能赋值），v.xy / v.zyx 是新的向量（shufflevector）
// #output: x 1 w 4 xy 1 2 zyx 3 2 1 xxyy 1 1 2 2
// #output: set 9 2 3 4
import std.core.io;

const F4 = #Vector(4, f32);
const F2 = #Vector(2, f32);
const F3 = #Vector(3, f32);

pub fn main() void {
    var v = F4{ 1, 2, 3, 4 };
    const xy: F2 = v.xy;
    const zyx: F3 = v.zyx;
    const xxyy: F4 = v.xxyy;
    io.println($"x {v.x} w {v.w} xy {xy.x} {xy.y} zyx {zyx.x} {zyx.y} {zyx.z} xxyy {xxyy.x} {xxyy.y} {xxyy.z} {xxyy.w}");
    v.x = 9;
    io.println($"set {v.x} {v.y} {v.z} {v.w}");
}
