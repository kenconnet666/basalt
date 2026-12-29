// #only: x86_64-windows, x86_64-linux, aarch64-linux, riscv64-linux, loongarch64-linux, powerpc64le-linux, s390x-linux, mips64el-linux, armv7-linux, i686-linux
// #output: trig true true true true true true true true
// #output: exp_log true true true true true true true
// #output: rounding -2 -1 -1 3 -3 2 1.4142135623730951
// #output: pow 1024 true -8 true
// f128 的数学函数：不链 C 库时是 std/crt/libm/quad.bsl（按目标导出 sinf128 或 sinl，LLVM 调的就是它们），和 f64 的值对照；
// 取整、整数的幂是精确的（精度本身由 quad.bsl 的测试和 mpmath 对照）；f80 的 fmal 在用例 f80_math
import std.io;

fn near(a: f128, b: f64) bool {
    const d = (a as f64) - b;
    const m = if (b < 0) -b else b;
    const t = 1e-15 * (if (m > 1) m else 1);
    return d <= t and d >= -t;
}

pub fn main() void {
    var h: f128 = 0.5;
    var m1: f128 = -1;
    var big: f128 = 1e22;
    _ = &h;
    _ = &m1;
    _ = &big;
    io.println($"trig {near(#sin(h), 0.479425538604203)} {near(#cos(h), 0.8775825618903728)} {near(#tan(h), 0.5463024898437905)} {near(#asin(h), 0.5235987755982989)} {near(#acos(h), 1.0471975511965979)} {near(#atan(h), 0.4636476090008061)} {near(#atan2(m1, m1), -2.356194490192345)} {near(#sin(big), -0.8522008497671888)}");
    var x: f128 = 2.5;
    _ = &x;
    io.println($"exp_log {near(#exp(h), 1.6487212707001282)} {near(#exp2(h), 1.4142135623730951)} {near(#log(h), -0.6931471805599453)} {#log2(h) == -1} {near(#log10(h), -0.3010299956639812)} {near(#pow(x, 3.5), 24.705294220065465)} {#log2(x * 3.2) == 3}");
    var a: f128 = -1.5;
    var b: f128 = -1.7;
    var two: f128 = 2;
    _ = &a;
    _ = &b;
    _ = &two;
    io.println($"rounding {#floor(a) as f64} {#ceil(a) as f64} {#trunc(b) as f64} {#round(x) as f64} {#round(-x) as f64} {#round_even(x) as f64} {#sqrt(two) as f64}");
    var eight: f128 = -8;
    _ = &eight;
    const nan = #pow(eight, 0.5);
    io.println($"pow {#pow(two, 10) as f64} {nan != nan} {#pow(-two, 3) as f64} {#pow(two, -16494) > 0}");
}
