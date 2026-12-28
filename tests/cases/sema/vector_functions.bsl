// 向量、矩阵的类型上没有函数：别的数学库（glam、GLM、Unity）的写法说这里怎么写
import std.core.math;
import std.core.math.{Mat3, Mat4, Vec3};

pub fn main() void {
    const x = Vec3{ 1, 0, 0 };
    const y = Vec3{ 0, 1, 0 };
    const m = Mat3.from_cols(x, y, math.cross(x, y)); // #error(S012): write 'math.mat3_from_cols(x, y, math.cross(x, y))'
    const i = Mat4.identity(); // #error(S012): write '#identity(Mat4)'
    const p = Mat4.perspective_rh(1.0, 1.5, 0.1, 100.0); // #error(S012): write 'math.perspective(1.0, 1.5, 0.1, 100.0)'
    const q = Mat4.from_translation(x); // #error(S012): write 'math.translation(x)'
    const s = Vec3.splat(2.0); // #error(S012): write '#splat(Vec3, 2.0)'
    const z = Vec3.zero(); // #error(S012): write '#zero(Vec3)'
    const v = Vec3.new(1, 2, 3); // #error(S012): write 'Vec3{ 1, 2, 3 }'
    _ = .{ m, i, p, q, s, z, v };
}
