//*
std.core.math：数和时间（用户 2026-12-12 定的文件夹）——这个文件是向量、矩阵的数学，同一个文件夹里还有
simd.bsl（std.core.simd：按向量宽度切循环、MXCSR）、decimal.bsl（std.core.decimal：内建十进制 d64 … d512 的运算）、time.bsl（std.core.time）、
big_int.bsl / big_rat.bsl / big_decimal.bsl / big_float.bsl（任意精度的 IntBig / RatBig / DecimalBig / FloatBig）、complex.bsl（复数 Complex(T)），都在这里转出：math.IntBig、math.RatBig、math.DecimalBig、math.FloatBig、math.Complex；fixed.bsl（二进制定点 #Fixed 的写法，检查器调）。

数学（std.md 第 4 节）：向量的点积、叉积、长度，矩阵（#Matrix）的行列式、求逆，3D 的变换和投影。

    const mvp = math.perspective(math.radians(60), 16.0 / 9.0, 0.1, 100) * math.look_at(eye, target, .{ 0, 1, 0 }) * model;
    const inv = math.inverse4(mvp) ?? return error.singular;

约定（自己定的）：列主序（同 #Matrix、GLSL；m[r, c] 是第 r 行第 c 列），右手坐标系（看向 -z），投影把深度映射到 [0, 1]
（Vulkan / D3D12 / Metal / WebGPU 的裁剪空间，同 GLM 的 perspectiveRH_ZO / orthoRH_ZO；Vulkan 要的 y 翻转由用的人自己乘），角度是弧度。
求逆、行列式用部分选主元的高斯-若尔当消元（N 是编译期的；比 4×4 的余子式展开慢一点，但稳、哪种大小都一样写）；
主元小到 1e-12（相对矩阵里最大的元素）就当奇异，给 null / 0。三角函数是 #sin / #cos / #tan（底下是 libm），双曲函数是这里的 sinh / cosh / tanh 和反过来的三个。
四元数 Quat 是 Vec4 的 (x, y, z, w)（w 是实部，同 GLSL / glTF 的排法）；表示旋转时是单位长度的。
f32 和 f64 是同一份（自己定的）：全部写在 Math(T) 里展开两次；模块里的名字是 f32 的（math.Vec3、math.dot……），
f64 的在 math.F64 里（math.F64.Vec3、math.F64.dot……）。
*//

// 任意精度的数（绑在一块 arena 上、带运算符；std.md 第 4 节）
pub import .big.big_int.{IntBig};
pub import .big.big_rat.{RatBig, Format, f16_format, bf16_format, f32_format, f64_format, f80_format, f128_format};
pub import .complex.{Complex}; // 复数（complex.bsl）
pub import .big.big_decimal.{DecimalBig}; // 任意精度的十进制（big_decimal.bsl）
pub import .big.big_float.{FloatBig}; // 任意精度的二进制浮点（big_float.bsl）
// 没有这些指令的目标上的软件实现：浮点（Soft(f32) / Soft(f64) / Soft(f128)，soft_float.bsl）、整数的除法和位运算（soft_int.bsl）；
// f128 的 __addtf3 这些（soft_f128_abi.bsl）、Cortex-M 的 __aeabi_* 这些（std.cortex_m 的 builtins.bsl）用它们
pub import .soft.soft_float;
pub import .soft.soft_int;

// 没定类型的常量：给 f32 的地方直接写 math.pi / 2，不用转
pub const pi = 3.14159265358979323846;
pub const tau = 6.28318530717958647692; // 一整圈
// 无穷和安静的 NaN（f64；隐式变成 f80 / f128，别的写 as）。没定类型的常量是精确的有理数，1.0 / 0.0 是编译错误（syntax.md 第 2 节）
pub const inf: f64 = #bit_cast(f64, 0x7ff0_0000_0000_0000 as u64);
pub const nan: f64 = #bit_cast(f64, 0x7ff8_0000_0000_0000 as u64);

/// 直角边是 x、y 的斜边 √(x² + y²)：中间不溢出、也不会小得没了（同 C 的 hypot）。f32、f64 这些都行
pub fn hypot(x: $T, y: T) T {
    const a = #abs(x);
    const b = #abs(y);
    const big = #max(a, b);
    if (big == 0 or big == inf as T) return big;
    const small = #min(a, b) / big;
    return big * #sqrt(1 + small * small);
}

/// 差在 eps 以内（绝对的）。f32、f64 都行
pub fn approx_eq(a: $T, b: T, eps: T) bool {
    return #abs(a - b) <= eps;
}

/// a 到 b 之间的 t 处：t 是 0 给 a、1 给 b，外面的照直线接着走（同着色器的 mix）
pub fn lerp(a: $T, b: T, t: T) T {
    return a + (b - a) * t;
}

/// t 从 a 走到 b 时从 0 缓缓起步、缓缓停到 1，外面的停在两头（同着色器的 smoothstep）。a 比 b 大的是反过来，从 1 到 0
pub fn smoothstep(a: $T, b: T, t: T) T {
    const u = #min(#max((t - a) / (b - a), 0), 1);
    return u * u * (3 - 2 * u);
}

/// 最大公约数。有一个是 0 的给另一个，都是 0 的给 0；有符号的照绝对值算
pub fn gcd(a: $T, b: T) T {
    var x = #abs(a);
    var y = #abs(b);
    while (y != 0) {
        const rest = x % y;
        x = y;
        y = rest;
    }
    return x as T;
}

/// 最小公倍数；有一个是 0 的给 0
pub fn lcm(a: $T, b: T) T {
    if (a == 0 or b == 0) return 0;
    return #abs(a / gcd(a, b) * b) as T;
}

// ---------------------------------------------------------------- 双曲函数，和它们底下的两个
// 都用 #exp、#log 和 Kahan 的那一步算（exp 舍入掉的误差正好被 log 抵掉），接近 0 也准到最后一两位；几种浮点、哪个平台都是这一份

/// e 的 x 次方减 1：x 很小时也准（直接减会把有效数字减没）
pub fn expm1(x: $T) T {
    const u = #exp(x);
    if (u == 1) return x;
    if (u - 1 == -1 or u == inf as T) return u - 1;
    return (u - 1) * x / #log(u);
}

/// ln(1 + x)：x 很小时也准
pub fn log1p(x: $T) T {
    const u = 1 + x;
    if (u == 1 or u == inf as T) return x;
    return #log(u) * x / (u - 1);
}

pub fn sinh(x: $T) T {
    const a = #abs(x);
    const half = #exp(a / 2); // e^a 会溢出、一半还不会的那一截
    const y = if (a < 20) (expm1(a) + expm1(a) / (expm1(a) + 1)) / 2 else half / 2 * half;
    return if (x < 0) -y else y;
}

pub fn cosh(x: $T) T {
    const a = #abs(x);
    const half = #exp(a / 2);
    return if (a < 20) (#exp(a) + 1 / #exp(a)) / 2 else half / 2 * half;
}

/// 两头平到 -1、1 的 S 形：压得住的失真、神经网络的激活
pub fn tanh(x: $T) T {
    const a = #abs(x);
    if (a > 45) return if (x < 0) -1 else 1; // f128 也早就到头了
    const t = expm1(2 * a);
    const y = t / (t + 2);
    return if (x < 0) -y else y;
}

pub fn asinh(x: $T) T {
    const a = #abs(x);
    const y = if (a > 1e8) #log(a) + #log(2 as T) else log1p(a + a * a / (1 + #sqrt(a * a + 1)));
    return if (x < 0) -y else y;
}

/// x 小于 1 的是 NaN
pub fn acosh(x: $T) T {
    if (x > 1e8) return #log(x) + #log(2 as T);
    const t = x - 1;
    return log1p(t + #sqrt(2 * t + t * t));
}

/// 正负 1 是无穷，外面的是 NaN
pub fn atanh(x: $T) T {
    const a = #abs(x);
    const y = log1p(2 * a / (1 - a)) / 2;
    return if (x < 0) -y else y;
}

test "双曲函数：对得上真值，小的数不丢精度，大的不提前溢出，正反来回一样" {
    const close: Fn(f64, f64) bool = |a, b| => #abs(a - b) <= #abs(b) * 4e-15;
    const one: f64 = 1;
    try #expect(close(sinh(one), 1.1752011936438014568)
        and close(cosh(one), 1.5430806348152437785)
        and close(tanh(one), 0.76159415595576488812));
    try #expect(close(asinh(one), 0.88137358701954302523)
        and close(acosh(one * 2), 1.3169578969248167086)
        and close(atanh(one / 2), 0.54930614433405484570));
    const tiny: f64 = 1e-10;
    try #expect(close(expm1(tiny), 1.00000000005e-10)
        and close(log1p(tiny), 9.9999999995e-11)
        and close(tanh(tiny), 1e-10)
        and close(sinh(-tiny), -1e-10));
    const far: f64 = 710;
    try #expect(close(sinh(far), 1.1169973830808557e308)
        and cosh(-far - 1) == inf
        and tanh(-far) == -1
        and tanh(inf) == 1
        and tanh(one - 1) == 0);
    try #expect(atanh(one) == inf and acosh(one / 2) != acosh(one / 2));
    for x in [_]f32{ -3, -0.2, 0, 0.7, 5 } {
        try #expect(#abs(asinh(sinh(x)) - x) < 1e-6 and #abs(atanh(tanh(x)) - x) < 2e-3);
    }
}

test "几列拼成矩阵：乘上去就是在那套坐标架里走" {
    const m = mat3_from_cols(.{ 0, 1, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 }); // 绕 z 转 90 度
    try #expect(m[1, 0] == 1 and m[0, 1] == -1 and #reduce_and(m * (Vec3{ 2, 3, 4 }) == Vec3{ -3, 2, 4 }));
    const t = mat4_from_cols(.{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 5, 6, 7, 1 });
    try #expect(#reduce_and(t * (Vec4{ 0, 0, 0, 1 }) == Vec4{ 5, 6, 7, 1 }));
}

test "hypot 不溢出，lerp 两头正好" {
    try #expect(hypot(3.0 as f64, 4) == 5 and hypot(0 as f32, 0) == 0);
    const far = hypot(-3e200 as f64, 4e200) / 5e200; // 平方会溢出
    try #expect(far > 0.999999 and far < 1.000001);
    try #expect(hypot(inf, 1) == inf and lerp(10.0 as f64, 20, 0.25) == 12.5 and lerp(1.0 as f32, 3, 1) == 3);
}

/// 一种精度的全部（T 是 f32 或 f64）
@instead(
    "pow", "sqrt", "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "exp", "ln", "log", "log2", "log10", "floor",
    "ceil", "round", "abs",
    "#pow(x, y), #sqrt(x), #log(x)"
)
@instead("pi", "math.pi")
@instead("tau", "two_pi", "math.tau")
@instead("inf", "infinity", "math.inf")
pub const Math(T: type) = struct {
    pub const Vec2 = #Vector(2, T);
    pub const Vec3 = #Vector(3, T);
    pub const Vec4 = #Vector(4, T);
    pub const Mat3 = #Matrix(3, 3, T);
    pub const Mat4 = #Matrix(4, 4, T);

    // ---------------------------------------------------------------- 标量

    pub fn radians(deg: T) T {
        return deg * ((pi / 180.0) as T);
    }

    pub fn degrees(rad: T) T {
        return rad * ((180.0 / pi) as T);
    }

    // clamp、lerp 是数的方法：x.clamp(lo, hi)、a.lerp(b, t)（std.core.math.num）

    // ---------------------------------------------------------------- 向量

    pub fn dot(a: Vec3, b: Vec3) T {
        return #reduce_add(a * b);
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return a.yzx * b.zxy - a.zxy * b.yzx; // 分量洗牌：整条向量算（逐个分量写的话 aarch64 上 SLP 拼成 2 + 1，第二遍 O2 才收拾干净）
    }

    pub fn length(a: Vec3) T {
        return #sqrt(dot(a, a));
    }

    // 单位长度的同方向向量；零向量原样给回
    pub fn normalize(a: Vec3) Vec3 {
        const n = length(a);
        if (n == 0) return a;
        return a * #splat(Vec3, 1.0 / n);
    }

    // ---------------------------------------------------------------- 行列式、求逆

    pub fn determinant4(m: Mat4) T {
        var a: [16]T = undefined;
        #store(a[0..], m);
        return determinant(4, &a);
    }

    pub fn determinant3(m: Mat3) T {
        var a: [9]T = undefined;
        #store(a[0..], m);
        return determinant(3, &a);
    }

    // 几列拼成一个矩阵：一套坐标架（右、前、上各朝哪）拼起来就是把东西摆成那样的旋转
    @also_called("from_cols", "from_columns", "mat3_from_axes", "make_float3x3")
    pub fn mat3_from_cols(x: Vec3, y: Vec3, z: Vec3) Mat3 {
        return .{ x.x, x.y, x.z, y.x, y.y, y.z, z.x, z.y, z.z };
    }

    @also_called("mat4_from_axes", "make_float4x4")
    pub fn mat4_from_cols(x: Vec4, y: Vec4, z: Vec4, w: Vec4) Mat4 {
        return .{ x.x, x.y, x.z, x.w, y.x, y.y, y.z, y.w, z.x, z.y, z.z, z.w, w.x, w.y, w.z, w.w };
    }

    // 逆矩阵；奇异（行列式是 0）的给 null
    pub fn inverse4(m: Mat4) ?Mat4 {
        var a: [16]T = undefined;
        #store(a[0..], m);
        if (!invert(4, &a)) return null;
        return #load(Mat4, a[0..]);
    }

    pub fn inverse3(m: Mat3) ?Mat3 {
        var a: [9]T = undefined;
        #store(a[0..], m);
        if (!invert(3, &a)) return null;
        return #load(Mat3, a[0..]);
    }

    // 列主序的 N×N（a[c * N + r]）就地求逆：部分选主元的高斯-若尔当，在 [A | I] 上消成 [I | A⁻¹]；奇异的给 false（a 不动）
    pub fn invert(comptime N: usize, a: *[N * N]T) bool {
        var w: [N][2 * N]f64 = undefined; // 行主序的增广矩阵，算的时候用 f64
        var big: f64 = 0;
        for r in [0..N) {
            for c in [0..N) {
                w[r][c] = a[c * N + r] as f64;
                w[r][N + c] = if (r == c) 1 else 0;
                big = #max(big, #abs(w[r][c]));
            }
        }
        if (big == 0) return false;
        for col in [0..N) {
            var p = col; // 这一列里绝对值最大的那行当主元
            for r in [col + 1 .. N) {
                if (#abs(w[r][col]) > #abs(w[p][col])) p = r;
            }
            if (#abs(w[p][col]) <= 1e-12 * big) return false;
            if (p != col) {
                const t = w[p];
                w[p] = w[col];
                w[col] = t;
            }
            const inv_p = 1.0 / w[col][col];
            for c in [0 .. 2 * N) { w[col][c] *= inv_p; }
            for r in [0..N) {
                if (r == col) continue;
                const f = w[r][col];
                if (f == 0) continue;
                for c in [0 .. 2 * N) { w[r][c] -= f * w[col][c]; }
            }
        }
        for r in [0..N) {
            for c in [0..N) { a[c * N + r] = w[r][N + c] as T; }
        }
        return true;
    }

    // 列主序的 N×N 的行列式：部分选主元的消元，主元的积（换一次行变一次号）
    pub fn determinant(comptime N: usize, a: *const [N * N]T) T {
        var w: [N][N]f64 = undefined;
        for r in [0..N) {
            for c in [0..N) { w[r][c] = a[c * N + r] as f64; }
        }
        var det: f64 = 1;
        for col in [0..N) {
            var p = col;
            for r in [col + 1 .. N) {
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
            for r in [col + 1 .. N) {
                const f = w[r][col] / w[col][col];
                for c in [col..N) { w[r][c] -= f * w[col][c]; }
            }
        }
        return det as T;
    }

    // ---------------------------------------------------------------- 变换

    pub fn translation(t: Vec3) Mat4 {
        var m = #identity(Mat4);
        m[0, 3] = t.x;
        m[1, 3] = t.y;
        m[2, 3] = t.z;
        return m;
    }

    pub fn scaling(s: Vec3) Mat4 {
        var m = #identity(Mat4);
        m[0, 0] = s.x;
        m[1, 1] = s.y;
        m[2, 2] = s.z;
        return m;
    }

    // 绕 axis（不用是单位长度）转 angle 弧度（右手：从轴的正方向看是逆时针；同 GLM 的 rotate）
    pub fn rotation(axis: Vec3, angle: T) Mat4 {
        const u = normalize(axis);
        const c = #cos(angle);
        const s = #sin(angle);
        const k = 1 - c;
        var m = #identity(Mat4);
        m[0, 0] = c + k * u.x * u.x;
        m[1, 0] = k * u.x * u.y + s * u.z;
        m[2, 0] = k * u.x * u.z - s * u.y;
        m[0, 1] = k * u.y * u.x - s * u.z;
        m[1, 1] = c + k * u.y * u.y;
        m[2, 1] = k * u.y * u.z + s * u.x;
        m[0, 2] = k * u.z * u.x + s * u.y;
        m[1, 2] = k * u.z * u.y - s * u.x;
        m[2, 2] = c + k * u.z * u.z;
        return m;
    }

    // 透视投影：竖直方向的视角 fovy（弧度）、宽高比、近远平面（都是正的距离）；深度映射到 [0, 1]
    pub fn perspective(fovy: T, aspect: T, near: T, far: T) Mat4 {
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
    pub fn orthographic(left: T, right: T, bottom: T, top: T, near: T, far: T) Mat4 {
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
        m[0, 0] = s.x;
        m[0, 1] = s.y;
        m[0, 2] = s.z;
        m[1, 0] = u.x;
        m[1, 1] = u.y;
        m[1, 2] = u.z;
        m[2, 0] = -f.x;
        m[2, 1] = -f.y;
        m[2, 2] = -f.z;
        m[0, 3] = -dot(s, eye);
        m[1, 3] = -dot(u, eye);
        m[2, 3] = dot(f, eye);
        return m;
    }

    // ---------------------------------------------------------------- 四元数

    pub const Quat = Vec4; // (x, y, z, w)

    pub const quat_identity = Quat{ 0, 0, 0, 1 };

    // 绕 axis（不用是单位长度）转 angle 弧度的旋转（同 rotation 的方向）
    pub fn quat_axis_angle(axis: Vec3, angle: T) Quat {
        const u = normalize(axis);
        const s = #sin(angle / 2);
        return .{ u.x * s, u.y * s, u.z * s, #cos(angle / 2) };
    }

    // a * b：先转 b、再转 a（同矩阵相乘的先后）
    pub fn quat_mul(a: Quat, b: Quat) Quat {
        return .{
            a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }

    pub fn quat_conjugate(q: Quat) Quat {
        return .{ -q.x, -q.y, -q.z, q.w };
    }

    pub fn quat_normalize(q: Quat) Quat {
        const n = #sqrt(#reduce_add(q * q));
        if (n == 0) return quat_identity;
        return q * #splat(Quat, 1.0 / n);
    }

    // 把 a 的方向转到 b 的方向、转得最少的那一下（两个都不用是单位长度）；正好相反时绕随便一根垂直的轴转半圈
    pub fn quat_between(a: Vec3, b: Vec3) Quat {
        const x = normalize(a);
        const y = normalize(b);
        const d = dot(x, y);
        if (d < -0.999999) {
            const side = cross(x, if (#abs(x.x) < 0.9) Vec3{ 1, 0, 0 } else Vec3{ 0, 1, 0 });
            return quat_axis_angle(side, pi as T);
        }
        const c = cross(x, y);
        return quat_normalize(.{ c.x, c.y, c.z, 1 + d });
    }

    // 三根轴（互相垂直的单位向量，右手的）各转到了哪 → 四元数：旋转矩阵的三列
    pub fn quat_from_axes(x: Vec3, y: Vec3, z: Vec3) Quat {
        const t = x.x + y.y + z.z;
        if (t > 0) {
            const s = #sqrt(t + 1) * 2;
            return .{ (y.z - z.y) / s, (z.x - x.z) / s, (x.y - y.x) / s, s / 4 };
        }
        if (x.x > y.y and x.x > z.z) {
            const s = #sqrt(1 + x.x - y.y - z.z) * 2;
            return .{ s / 4, (y.x + x.y) / s, (z.x + x.z) / s, (y.z - z.y) / s };
        }
        if (y.y > z.z) {
            const s = #sqrt(1 + y.y - x.x - z.z) * 2;
            return .{ (y.x + x.y) / s, s / 4, (z.y + y.z) / s, (z.x - x.z) / s };
        }
        const s = #sqrt(1 + z.z - x.x - y.y) * 2;
        return .{ (z.x + x.z) / s, (z.y + y.z) / s, s / 4, (x.y - y.x) / s };
    }

    // 用单位四元数转一个向量：v' = q v q*（展开成 t = 2 (u × v)，v' = v + w t + u × t）
    pub fn quat_rotate(q: Quat, v: Vec3) Vec3 {
        const u = Vec3{ q.x, q.y, q.z };
        const t = cross(u, v) * #splat(Vec3, 2);
        return v + t * #splat(Vec3, q.w) + cross(u, t);
    }

    // 单位四元数 → 旋转矩阵
    pub fn quat_to_mat3(q: Quat) Mat3 {
        const x = q.x;
        const y = q.y;
        const z = q.z;
        const w = q.w;
        var m = #identity(Mat3);
        m[0, 0] = 1 - 2 * (y * y + z * z);
        m[0, 1] = 2 * (x * y - w * z);
        m[0, 2] = 2 * (x * z + w * y);
        m[1, 0] = 2 * (x * y + w * z);
        m[1, 1] = 1 - 2 * (x * x + z * z);
        m[1, 2] = 2 * (y * z - w * x);
        m[2, 0] = 2 * (x * z - w * y);
        m[2, 1] = 2 * (y * z + w * x);
        m[2, 2] = 1 - 2 * (x * x + y * y);
        return m;
    }

    // 同上，四乘四的（没有平移）
    pub fn quat_to_mat4(q: Quat) Mat4 {
        const r = quat_to_mat3(q);
        var m = #identity(Mat4);
        for i in [0..3) { for k in [0..3) { m[i, k] = r[i, k]; } }
        return m;
    }

    // 球面插值（t 从 0 到 1）：走短的那条弧；两个很接近时退成线性插值再单位化
    pub fn quat_slerp(a: Quat, b_in: Quat, t: T) Quat {
        var b = b_in;
        var d = #reduce_add(a * b);
        if (d < 0) { // 反过来的那个是同一个旋转：走短弧
            b = -b;
            d = -d;
        }
        if (d > 0.9995) return quat_normalize(a + (b - a) * #splat(Quat, t));
        const theta = #acos(d);
        const s = #sin(theta);
        const wa = #sin((1 - t) * theta) / s;
        const wb = #sin(t * theta) / s;
        return a * #splat(Quat, wa) + b * #splat(Quat, wb);
    }
};

// 单独的模块不依赖向量库的其余部分。保留显式导入和转出。
pub import .operators.{operator⋅, operator×, operator⊗, operator≈};

pub const F64 = Math(f64);
const F32 = Math(f32);

// 模块里的名字：f32 的那份（函数的别名，调它就是调 Math(f32) 里的那个）
pub const Vec2 = F32.Vec2;
pub const Vec3 = F32.Vec3;
pub const Vec4 = F32.Vec4;
pub const Mat3 = F32.Mat3;
pub const Mat4 = F32.Mat4;
pub const radians = F32.radians;
pub const degrees = F32.degrees;
pub const cross = F32.cross;
pub const determinant4 = F32.determinant4;
pub const determinant3 = F32.determinant3;
pub const mat3_from_cols = F32.mat3_from_cols;
pub const mat4_from_cols = F32.mat4_from_cols;
pub const inverse4 = F32.inverse4;
pub const inverse3 = F32.inverse3;
pub const translation = F32.translation;
pub const scaling = F32.scaling;
pub const rotation = F32.rotation;
pub const perspective = F32.perspective;
pub const orthographic = F32.orthographic;
pub const look_at = F32.look_at;
pub const Quat = F32.Quat;
pub const quat_identity = F32.quat_identity;
pub const quat_axis_angle = F32.quat_axis_angle;
pub const quat_mul = F32.quat_mul;
pub const quat_conjugate = F32.quat_conjugate;
pub const quat_normalize = F32.quat_normalize;
pub const quat_rotate = F32.quat_rotate;
pub const quat_to_mat3 = F32.quat_to_mat3;
pub const quat_to_mat4 = F32.quat_to_mat4;
pub const quat_slerp = F32.quat_slerp;
pub const quat_between = F32.quat_between;
pub const quat_from_axes = F32.quat_from_axes;

// 点乘、长度、单位向量：几个分量都行（2、3、4……），f32、f64 都行
pub fn dot(a: #Vector($N, $T), b: #Vector(N, T)) T {
    return #reduce_add(a * b);
}

pub fn length(a: #Vector($N, $T)) T {
    return #sqrt(#reduce_add(a * a));
}

/// 两点离多远
pub fn distance(a: #Vector($N, $T), b: #Vector(N, T)) T { return length(a - b); }

/// 单位长度的同方向向量；零向量原样给回
pub fn normalize(a: #Vector($N, $T)) #Vector(N, T) {
    const n = length(a);
    if (n == 0) return a;
    return a * #splat(#Vector(N, T), 1.0 / n);
}

/// 去掉 v 沿着 n 的那一截，剩下的躺在以 n 为法线的平面里（n 是单位向量）：贴着墙滑、把“上”摆正
@also_called("project_on_plane", "perp", "reject", "slide")
pub fn on_plane(v: #Vector($N, $T), n: #Vector(N, T)) #Vector(N, T) {
    return v - n * #splat(#Vector(N, T), dot(v, n));
}

/// v 撞上法线是 n 的面，弹开以后往哪去（n 是单位向量，v 多长还是多长）
@also_called("bounce")
pub fn reflect(v: #Vector($N, $T), n: #Vector(N, T)) #Vector(N, T) {
    return v - n * #splat(#Vector(N, T), 2 * dot(v, n));
}

// 带编译期参数的两个：转发给 f32 的那份
pub fn invert(comptime N: usize, a: *[N * N]f32) bool {
    return F32.invert(N, a);
}

pub fn determinant(comptime N: usize, a: *const [N * N]f32) f32 {
    return F32.determinant(N, a);
}
