// Cortex-M33（ARMv8-M Mainline，带单精度的 FPU）：起得来、浮点、整数除法
// #targets: thumbv8m.main-none
// #output: m33 ok
import std.cortex_m;

pub fn main() void {
    const x: f32 = #black_box(2.5 as f32);
    const n: u32 = #black_box(84 as u32);
    cortex_m.semihosting.println(if (x * 2.0 == 5.0 and n / 2 == 42) "m33 ok" else "m33 wrong");
}
