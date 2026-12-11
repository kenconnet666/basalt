//*
数学（std.md 第 4 节）：向量的点积、叉积、长度，矩阵（#Matrix）的行列式、求逆，3D 的变换和投影。

    const mvp = math.perspective(math.radians(60), 16.0 / 9.0, 0.1, 100) * math.look_at(eye, target, .{ 0, 1, 0 }) * model;
    const inv = math.inverse4(mvp) orelse return error.singular;

约定（自己定的）：列主序（同 #Matrix、GLSL；m[r, c] 是第 r 行第 c 列），右手坐标系（看向 -z），投影把深度映射到 [0, 1]
（Vulkan / D3D12 / Metal / WebGPU 的裁剪空间，同 GLM 的 perspectiveRH_ZO / orthoRH_ZO；Vulkan 要的 y 翻转由用的人自己乘），角度是弧度。
求逆、行列式用部分选主元的高斯-若尔当消元（N 是编译期的；比 4×4 的余子式展开慢一点，但稳、哪种大小都一样写）；
主元小到 1e-12（相对矩阵里最大的元素）就当奇异，给 null / 0。三角函数是 #sin / #cos / #tan（底下是 libm）。
*//

pub const pi: f64 = 3.14159265358979323846;

pub const Vec3 = #Vector(3, f32);
pub const Vec4 = #Vector(4, f32);
pub const Mat3 = #Matrix(3, 3, f32);
pub const Mat4 = #Matrix(4, 4, f32);

// ---------------------------------------------------------------- 标量

pub fn radians(deg: f32) f32 {
    return deg * ((pi / 180.0) as f32);
}

pub fn degrees(rad: f32) f32 {
    return rad * ((180.0 / pi) as f32);
}

pub fn clamp(x: f32, lo: f32, hi: f32) f32 {
    return #min(#max(x, lo), hi);
}

pub fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

// 差在 eps 以内（绝对的；比较接近 0 的值用它）
pub fn approx_eq(a: f32, b: f32, eps: f32) bool {
    return #abs(a - b) <= eps;
}

// ---------------------------------------------------------------- 向量

pub fn dot(a: Vec3, b: Vec3) f32 {
    return #reduce_add(a * b);
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

pub fn length(a: Vec3) f32 {
    return #sqrt(dot(a, a));
}

// 单位长度的同方向向量；零向量原样给回
pub fn normalize(a: Vec3) Vec3 {
    const n = length(a);
    if (n == 0) return a;
    return a * #splat(Vec3, 1.0 / n);
}

// ---------------------------------------------------------------- 行列式、求逆

pub fn determinant4(m: Mat4) f32 {
    var a: [16]f32 = undefined;
    #store(a[0..], m);
    return determinant(4, &a);
}

pub fn determinant3(m: Mat3) f32 {
    var a: [9]f32 = undefined;
    #store(a[0..], m);
    return determinant(3, &a);
}

// 逆矩阵；奇异（行列式是 0）的给 null
pub fn inverse4(m: Mat4) ?Mat4 {
    var a: [16]f32 = undefined;
    #store(a[0..], m);
    if (!invert(4, &a)) return null;
    return #load(Mat4, a[0..]);
}

pub fn inverse3(m: Mat3) ?Mat3 {
    var a: [9]f32 = undefined;
    #store(a[0..], m);
    if (!invert(3, &a)) return null;
    return #load(Mat3, a[0..]);
}

// 列主序的 N×N（a[c * N + r]）就地求逆：部分选主元的高斯-若尔当，在 [A | I] 上消成 [I | A⁻¹]；奇异的给 false（a 不动）
pub fn invert(comptime N: usize, a: *[N * N]f32) bool {
    var w: [N][2 * N]f64 = undefined; // 行主序的增广矩阵，算的时候用 f64
    var big: f64 = 0;
    for (0..N) |r| {
        for (0..N) |c| {
            w[r][c] = a[c * N + r] as f64;
            w[r][N + c] = if (r == c) 1 else 0;
            big = #max(big, #abs(w[r][c]));
        }
    }
    if (big == 0) return false;
    for (0..N) |col| {
        var p = col; // 这一列里绝对值最大的那行当主元
        for (col + 1..N) |r| {
            if (#abs(w[r][col]) > #abs(w[p][col])) p = r;
        }
        if (#abs(w[p][col]) <= 1e-12 * big) return false;
        if (p != col) {
            const t = w[p];
            w[p] = w[col];
            w[col] = t;
        }
        const inv_p = 1.0 / w[col][col];
        for (0..2 * N) |c| w[col][c] *= inv_p;
        for (0..N) |r| {
            if (r == col) continue;
            const f = w[r][col];
            if (f == 0) continue;
            for (0..2 * N) |c| w[r][c] -= f * w[col][c];
        }
    }
    for (0..N) |r| {
        for (0..N) |c| a[c * N + r] = w[r][N + c] as f32;
    }
    return true;
}

// 列主序的 N×N 的行列式：部分选主元的消元，主元的积（换一次行变一次号）
pub fn determinant(comptime N: usize, a: *const [N * N]f32) f32 {
    var w: [N][N]f64 = undefined;
    for (0..N) |r| {
        for (0..N) |c| w[r][c] = a[c * N + r] as f64;
    }
    var det: f64 = 1;
    for (0..N) |col| {
        var p = col;
        for (col + 1..N) |r| {
            if (#abs(w[r][col]) > #abs(w[p][col])) p = r;
        }
        if (w[p][col] == 0) return 0;
        if (p != col) {
            const t = w[p];
            w[p] = w[col];
            w[col] = t;
            det = -det;
        }
        det *= w[col][col];
        for (col + 1..N) |r| {
            const f = w[r][col] / w[col][col];
            for (col..N) |c| w[r][c] -= f * w[col][c];
        }
    }
    return det as f32;
}

// ---------------------------------------------------------------- 变换

pub fn translation(t: Vec3) Mat4 {
    var m = #identity(Mat4);
    m[0, 3] = t[0];
    m[1, 3] = t[1];
    m[2, 3] = t[2];
    return m;
}

pub fn scaling(s: Vec3) Mat4 {
    var m = #identity(Mat4);
    m[0, 0] = s[0];
    m[1, 1] = s[1];
    m[2, 2] = s[2];
    return m;
}

// 绕 axis（不用是单位长度）转 angle 弧度（右手：从轴的正方向看是逆时针；同 GLM 的 rotate）
pub fn rotation(axis: Vec3, angle: f32) Mat4 {
    const u = normalize(axis);
    const c = #cos(angle);
    const s = #sin(angle);
    const k = 1 - c;
    var m = #identity(Mat4);
    m[0, 0] = c + k * u[0] * u[0];
    m[1, 0] = k * u[0] * u[1] + s * u[2];
    m[2, 0] = k * u[0] * u[2] - s * u[1];
    m[0, 1] = k * u[1] * u[0] - s * u[2];
    m[1, 1] = c + k * u[1] * u[1];
    m[2, 1] = k * u[1] * u[2] + s * u[0];
    m[0, 2] = k * u[2] * u[0] + s * u[1];
    m[1, 2] = k * u[2] * u[1] - s * u[0];
    m[2, 2] = c + k * u[2] * u[2];
    return m;
}

// 透视投影：竖直方向的视角 fovy（弧度）、宽高比、近远平面（都是正的距离）；深度映射到 [0, 1]
pub fn perspective(fovy: f32, aspect: f32, near: f32, far: f32) Mat4 {
    const t = #tan(fovy / 2);
    var m: Mat4 = #zero(Mat4);
    m[0, 0] = 1 / (aspect * t);
    m[1, 1] = 1 / t;
    m[2, 2] = far / (near - far);
    m[3, 2] = -1;
    m[2, 3] = -(far * near) / (far - near);
    return m;
}

// 正交投影：深度映射到 [0, 1]
pub fn orthographic(left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32) Mat4 {
    var m = #identity(Mat4);
    m[0, 0] = 2 / (right - left);
    m[1, 1] = 2 / (top - bottom);
    m[2, 2] = -1 / (far - near);
    m[0, 3] = -(right + left) / (right - left);
    m[1, 3] = -(top + bottom) / (top - bottom);
    m[2, 3] = -near / (far - near);
    return m;
}

// 视图矩阵：在 eye 看向 center，up 是大概的上方
pub fn look_at(eye: Vec3, center: Vec3, up: Vec3) Mat4 {
    const f = normalize(center - eye);
    const s = normalize(cross(f, up));
    const u = cross(s, f);
    var m = #identity(Mat4);
    m[0, 0] = s[0];
    m[0, 1] = s[1];
    m[0, 2] = s[2];
    m[1, 0] = u[0];
    m[1, 1] = u[1];
    m[1, 2] = u[2];
    m[2, 0] = -f[0];
    m[2, 1] = -f[1];
    m[2, 2] = -f[2];
    m[0, 3] = -dot(s, eye);
    m[1, 3] = -dot(u, eye);
    m[2, 3] = dot(f, eye);
    return m;
}
