// f80 的数学函数：sqrt 是 x87 的指令，别的调 C 库的 sinl 这类（mingw 和 glibc 都有）；f16 / bf16 提到 f32 算
// #only: x86_64（f80 是 x87 的；C 的 __float128 也只在 x86 上）
// #not: android（那里 C 的 long double 是四精度：f80 调 C 库的数学函数检查时报错，用例 sema/f80_android）
// #output: sqrt 1.414 1.414 1.4142135623730950488
// #output: floor 2 2 sin 0.909 0.9092974268256816954 fma 6
// #output: minmax 1 3 2 2 hash true
import std.io;

pub fn main() void {
    var h: f16 = 2.0;
    var b: bf16 = 2.0;
    var x: f80 = 2.0;
    var q: f128 = 2.0;
    _ = .{ &h, &b, &x, &q };
    io.println($"sqrt {#sqrt(h)} {#sqrt(b)} {#sqrt(x)}");
    io.println($"floor {#floor(h + 0.5)} {#floor(x + 0.5)} sin {#sin(h)} {#sin(x)} fma {#fma(x, x, x)}");
    io.println($"minmax {#min(h, 1.0)} {#max(x, 3.0)} {#abs(-q)} {#abs(-b)} hash {#hash(h) != #hash(x) and #hash(q) != 0}");
}
