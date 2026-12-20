// CI 排查（2026-12-19）：Windows 的 CI 上浮点常量的指数位被清掉，这里打出几个常量的位模式（期望 3fe0000000000000 3c8efa35 8000000000000000）
import std.io;

const A: f64 = 0.5;
const B: f32 = 0.0174532925;
const Z: f64 = -0.0;

pub fn main() void {
    var x: f64 = 0.5;
    var y: f32 = 0.0174532925;
    io.println($"{#bit_cast(u64, A):x} {#bit_cast(u64, x):x} {#bit_cast(u32, B):x} {#bit_cast(u32, y):x} {#bit_cast(u64, Z):x}");
}
