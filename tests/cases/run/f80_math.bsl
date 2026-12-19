// #release
// #only: x86_64, i686
// #not: x86_64-linux-musl, x86_64-android
// #output: trig true true true true true true true
// #output: exp_log true true true true true true true
// #output: rounding -2 -1 -1 3 -3 0
// #output: pow -8 true true 1 1 1
// #output: big true
// #output: fma true true
// f80 的数学函数：不链 C 库时是 std/crt/libm/x87.bsl（x87 的指令算），和 f64 的值对照（相对误差 1e-15 以内）；取整、pow 的边界精确
import std.io;

fn near(a: f80, b: f64, tol: f64) bool {
    const d = (a as f64) - b;
    const m = if (b < 0) -b else b;
    const t = tol * (if (m > 1) m else 1);
    return d <= t and d >= -t;
}

pub fn main() void {
    var h: f80 = 0.5;
    var m1: f80 = -1;
    _ = &h;
    _ = &m1;
    io.println($"trig {near(#sin(h), 0.479425538604203, 1e-15)} {near(#cos(h), 0.8775825618903728, 1e-15)} {near(#tan(h), 0.5463024898437905, 1e-15)} {near(#asin(h), 0.5235987755982989, 1e-15)} {near(#acos(h), 1.0471975511965979, 1e-15)} {near(#atan(h), 0.4636476090008061, 1e-15)} {near(#atan2(m1, m1), -2.356194490192345, 1e-15)}");
    var x: f80 = 2.5;
    _ = &x;
    io.println($"exp_log {near(#exp(h), 1.6487212707001282, 1e-15)} {near(#exp2(h), 1.4142135623730951, 1e-15)} {near(#log(h), -0.6931471805599453, 1e-15)} {near(#log2(h), -1, 0)} {near(#log10(h), -0.3010299956639812, 1e-15)} {near(#pow(x, 3.5), 24.705294220065465, 1e-15)} {near(#log2(x * 3.2), 3, 0)}");
    var a: f80 = -1.5;
    var b: f80 = -1.7;
    var c: f80 = 0.49999999999999999;
    _ = &a;
    _ = &b;
    _ = &c;
    io.println($"rounding {#floor(a) as f64} {#ceil(a) as f64} {#trunc(b) as f64} {#round(x) as f64} {#round(-x) as f64} {#round(c) as f64}");
    var two: f80 = -2;
    var eight: f80 = -8;
    var zero: f80 = 0;
    var one: f80 = 1;
    _ = &one;
    _ = &two;
    _ = &eight;
    _ = &zero;
    const nan = #pow(eight, 0.5);
    const inf = #pow(zero, -1);
    io.println($"pow {#pow(two, 3) as f64} {nan != nan} {inf > 1e4000} {#pow(nan, 0) as f64} {#pow(m1, inf) as f64} {#pow(one, nan) as f64}");
    var big: f80 = 1e10;
    _ = &big;
    io.println($"big {near(#sin(big), -0.48750602508751067, 1e-9)}"); // fprem1 按 x87 的 π 约减：大参数误差大一些
    // (1 + 2^-40)(1 - 2^-40) - 1 = -2^-80：积舍入到 64 位尾数是 1，只有融合乘加留得住（不链 C 库时是 quad.bsl 的 bs_fma80）
    var p: f80 = 1.0 + 9.094947017729282379150390625e-13;
    var q: f80 = 1.0 - 9.094947017729282379150390625e-13;
    _ = &p;
    _ = &q;
    io.println($"fma {(#fma(p, q, m1) as f64) == -8.271806125530277e-25} {((p * q + m1) as f64) == 0}");
}
