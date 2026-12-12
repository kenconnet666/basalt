// #where（syntax.md 第 6.2 节，同 Fortran 的 WHERE）：两个块都跑，块里给向量的赋值只写掩码是 true（else 块里是 false）的分量；
// 套着的 #where 和外层的掩码与起来；复合赋值一样
// #output: y 1 4 3 8
// #output: z 1 3 1 50
// #release
import std.core.io;

const F4 = #Vector(4, f32);

pub fn main() void {
    const x = F4{ -1, 2, -3, 4 };
    var y = #splat(F4, 0.0);
    #where (x < #splat(F4, 0.0)) {
        y = -x;
    } else {
        y = x * 2;
    }
    io.println($"y {y.x} {y.y} {y.z} {y.w}");
    var z = #splat(F4, 1.0);
    #where (x > #splat(F4, 0.0)) {
        z += x;
        #where (x > #splat(F4, 3.0)) {
            z *= 10;
        }
    }
    io.println($"z {z.x} {z.y} {z.z} {z.w}");
}
