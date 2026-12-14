// sets.bsl 经 pub import 转出的运算符
pub fn operator≈(a: f64, b: f64) bool {
    const d = if (a > b) a - b else b - a;
    return d < 1e-9;
}
