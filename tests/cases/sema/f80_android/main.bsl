// 安卓 x86_64 上 C 的 long double 是四精度：f80 调 C 库的（floorl、powl）和 f80 ↔ f128 的转换报错，x87 自己有的 sqrt 照用
pub fn main() void {
    const x: f80 = 2.5;
    _ = #sqrt(x);
    _ = #floor(x); // #error(S002): '#floor' on f80 calls the C library's floorl
    _ = x ** 0.5; // #error(S002): '**' on f80 calls the C library's powl
    const q: f128 = x; // #error(S002): converting between f80 and f128
    _ = q;
    const back = (1.5 as f128) as f80; // #error(S002): converting between f80 and f128
    _ = back;
    const d: f64 = 1.5;
    const wide: f80 = d; // f64 → f80 照常
    _ = wide;
}
