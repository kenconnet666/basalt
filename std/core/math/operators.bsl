// 数学符号的默认含义。由加载器按需引入，用户类型和显式导入的重载优先（syntax.md 第 6.4 节）。

// 点积：u ⋅ v（整数、浮点的向量）
pub fn operator⋅(a: #Vector($N, $T), b: #Vector(N, T)) T {
    return #reduce_add(a * b);
}

// 叉积：u × v（三个分量的）
pub fn operator×(a: #Vector(3, $T), b: #Vector(3, T)) #Vector(3, T) {
    return a.yzx * b.zxy - a.zxy * b.yzx;
}

// 外积：u ⊗ v 是 R × C 的矩阵（第 r 行第 c 列是 u[r] * v[c]）：u 当一列、v 当一行乘
pub fn operator⊗(a: #Vector($R, $T), b: #Vector($C, T)) #Matrix(R, C, T) {
    return (a as #Matrix(R, 1, T)) * (b as #Matrix(1, C, T));
}

// 近似相等：照 Julia 的 isapprox——差不超过两边里大的那个乘相对误差 √ε（f32 约 3.5e-4、f64 约 1.5e-8）；
// 一样的值（含一样的无穷）算相等，NaN 不等；向量按欧氏范数比。接近 0 的值比相对误差没意义：用 Math(T).approx_eq 给绝对的误差
pub fn operator≈(a: f64, b: f64) bool {
    return close(f64, a, b);
}

pub fn operator≈(a: f32, b: f32) bool {
    return close(f32, a, b);
}

pub fn operator≈(a: #Vector($N, $T), b: #Vector(N, T)) bool {
    // 先缩放，避免平方把有限的大数变成无穷、小数变成 0。非有限值只接受各分量完全相等。
    var equal = true;
    var finite = true;
    var scale: T = 0;
    for i in [0..N) {
        if (a[i] != b[i]) equal = false;
        if (a[i] - a[i] != 0 or b[i] - b[i] != 0) finite = false;
        scale = #max(scale, #max(#abs(a[i]), #abs(b[i])));
    }
    if (equal or !finite) return equal;
    const x = a / #splat(#Vector(N, T), scale);
    const y = b / #splat(#Vector(N, T), scale);
    const d = x - y;
    return #sqrt(#reduce_add(d * d)) <= rel_tol(T) * #max(#sqrt(#reduce_add(x * x)), #sqrt(#reduce_add(y * y)));
}

fn close(T: type, a: T, b: T) bool {
    if (a == b) return true;
    if (a - a != 0 or b - b != 0) return false;
    return #abs(a - b) <= rel_tol(T) * #max(#abs(a), #abs(b));
}

// √ε：f32 是 2^-11.5、f64 是 2^-26
fn rel_tol(T: type) T {
    if (T == f32) {
        return 3.4526698300124393e-4;
    } else if (T == f64) {
        return 1.4901161193847656e-8;
    } else {
        #compile_error("'≈' compares f32 or f64 (and vectors of them)");
    }
}
