// std.core.math（std.md 第 4 节）和初等函数的内建：#sin / #cos / #tan / #atan2 / #exp / #log / #pow（运行时、编译期、向量）；
// 点积、叉积、单位化；行列式、求逆（逆乘回去是单位阵、奇异的给 null；?Mat4 这样的可选矩阵）；平移、缩放、旋转；透视、正交投影的深度落在 [0, 1]；look_at；四元数（旋转、相乘、转成矩阵、球面插值）
// #output: builtins 0.479426 0.479426 0.540302 0.785398 1024 3 20.0855
// #output: vec 32 0 0 1 1
// #output: det -2 0 24
// #output: inverse ok ok null
// #output: transform 2 3 4 | 0 1 0 | 3 4 5
// #output: perspective 0 1 0.5
// #output: ortho -1 1 0 1
// #output: look_at 0 0 0 | 0 0 -5
// #output: quat 0 1 | -1 0 | 0 1 | 0.707 0.707
// #output: f64 1e-15 true 0.707106781187 inverse ok
// #release
import std.core.io;
import std.core.math;

const D = math.F64; // f64 的那份

const ct_sin = #sin(0.5);
const ct_pow = #pow(2.0, 10.0);

fn r(x: f32) f32 {
    const y = #round(x * 1000) / 1000; // 打出来对得上：舍到 3 位（-0 当 0）
    return if (y == 0) 0 else y;
}

pub fn main() void {
    var x: f64 = 0.5;
    const v = #Vector(4, f32){ 0.0, 1.0, 2.0, 3.0 };
    const e = #exp(v);
    io.println($"builtins {#sin(x):.6} {ct_sin:.6} {#cos(1.0):.6} {#atan2(1.0, 1.0):.6} {ct_pow} {#log10(1000.0)} {e[3]:.4}");
    x += 1;

    const a = math.Vec3{ 1, 2, 3 };
    const b = math.Vec3{ 4, 5, 6 };
    const c = math.cross(math.Vec3{ 1, 0, 0 }, math.Vec3{ 0, 1, 0 });
    io.println($"vec {math.dot(a, b)} {c[0]} {c[1]} {c[2]} {r(math.length(math.normalize(b)))}");

    const m2 = math.Mat3{ 1, 2, 0, 3, 4, 0, 0, 0, 1 }; // 列主序：左上 2×2 是 [1 3; 2 4]
    const sing = math.Mat3{ 1, 2, 3, 2, 4, 6, 0, 0, 1 }; // 前两列成比例
    const d4 = math.scaling(.{ 2, 3, 4 });
    io.println($"det {r(math.determinant3(m2))} {r(math.determinant3(sing))} {r(math.determinant4(d4))}");

    const m = math.translation(.{ 1, 2, 3 }) * math.rotation(.{ 1, 1, 0 }, 0.7) * math.scaling(.{ 2, 1, 0.5 });
    const inv = math.inverse4(m) orelse unreachable;
    const back = inv * m;
    var ok = true;
    for (0..4) |i| {
        for (0..4) |j| {
            const want: f32 = if (i == j) 1 else 0;
            if (!math.approx_eq(back[i, j], want, 1e-5)) ok = false;
        }
    }
    const inv3 = math.inverse3(m2) orelse unreachable;
    const back3 = inv3 * m2;
    const ok3 = math.approx_eq(back3[0, 0], 1, 1e-6) and math.approx_eq(back3[0, 1], 0, 1e-6) and math.approx_eq(back3[1, 1], 1, 1e-6);
    io.println($"inverse {if (ok) "ok" else "bad"} {if (ok3) "ok" else "bad"} {if (math.inverse3(sing) == null) "null" else "some"}");

    const p = math.translation(.{ 1, 2, 3 }) * math.Vec4{ 1, 1, 1, 1 };
    const rz = math.rotation(.{ 0, 0, 1 }, math.radians(90)) * math.Vec4{ 1, 0, 0, 1 };
    const sp = math.scaling(.{ 3, 4, 5 }) * math.Vec4{ 1, 1, 1, 1 };
    io.println($"transform {p[0]} {p[1]} {p[2]} | {r(rz[0])} {r(rz[1])} {r(rz[2])} | {sp[0]} {sp[1]} {sp[2]}");

    // 透视：近平面上的点深度 0、远平面 1；中间某处的
    const proj = math.perspective(math.radians(60), 1.5, 1, 9);
    const near = proj * math.Vec4{ 0, 0, -1, 1 };
    const far = proj * math.Vec4{ 0, 0, -9, 1 };
    const mid = proj * math.Vec4{ 0, 0, -1.8, 1 };
    io.println($"perspective {r(near[2] / near[3])} {r(far[2] / far[3])} {r(mid[2] / mid[3])}");
    const ortho = math.orthographic(-2, 2, -1, 1, 0, 10);
    const o1 = ortho * math.Vec4{ -2, 1, 0, 1 };
    const o2 = ortho * math.Vec4{ 0, 0, -10, 1 };
    io.println($"ortho {r(o1[0])} {r(o1[1])} {r(o1[2])} {r(o2[2])}");

    // look_at：眼睛在原点，看的点在 -z 上
    const view = math.look_at(.{ 3, 4, 5 }, .{ 3, 4, 0 }, .{ 0, 1, 0 });
    const ve = view * math.Vec4{ 3, 4, 5, 1 };
    const vc = view * math.Vec4{ 3, 4, 0, 1 };
    io.println($"look_at {r(ve[0])} {r(ve[1])} {r(ve[2])} | {r(vc[0])} {r(vc[1])} {r(vc[2])}");

    // 四元数：绕 z 转 90°（x → y）、转两次（x → -x）、和矩阵一样、球面插值一半是 45°
    const q = math.quat_axis_angle(.{ 0, 0, 1 }, math.radians(90));
    const qx = math.quat_rotate(q, .{ 1, 0, 0 });
    const q2 = math.quat_rotate(math.quat_mul(q, q), .{ 1, 0, 0 });
    const qm = math.quat_to_mat4(q) * math.Vec4{ 1, 0, 0, 1 };
    const half = math.quat_rotate(math.quat_slerp(math.quat_identity, q, 0.5), .{ 1, 0, 0 });
    io.println($"quat {r(qx[0])} {r(qx[1])} | {r(q2[0])} {r(q2[1])} | {r(qm[0])} {r(qm[1])} | {r(half[0])} {r(half[1])}");

    // f64 的那份（math.F64，同一份代码展开的）：精度是 f64 的（f32 的 1 + 1e-15 就是 1）
    const tiny = D.dot(.{ 1 + 1e-15, 0, 0 }, .{ 1, 0, 0 }) - 1;
    const dq = D.quat_axis_angle(.{ 0, 0, 1 }, D.radians(90));
    const dhalf = D.quat_rotate(D.quat_slerp(D.quat_identity, dq, 0.5), .{ 1, 0, 0 });
    const dm = D.Mat4{ 2, 0, 0, 0, 0, 3, 0, 0, 0, 0, 4, 0, 1, 2, 3, 1 };
    const dinv = D.inverse4(dm).?;
    const round_trip = dm * dinv;
    io.println($"f64 {#round(tiny * 1e15) * 1e-15} {tiny > 0} {dhalf[0]:.12} inverse {if (D.approx_eq(round_trip[0, 0], 1, 1e-12) and D.approx_eq(round_trip[3, 0], 0, 1e-12)) "ok" else "bad"}");
}
