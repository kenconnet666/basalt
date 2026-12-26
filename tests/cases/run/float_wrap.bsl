// 浮点的取余 x.wrap(by)：落在 [0, by) 里，负的从另一头绕回来，很小的负数不会正好等于 by
// #output: 0.5 0.75 0 0
// #output: true
import std.io;

pub fn main() void {
    const a: f32 = 2.5;
    const b: f32 = -0.25;
    const c: f64 = 6;
    const tiny: f32 = -1e-12;
    io.println($"{a.wrap(1)} {b.wrap(1)} {c.wrap(2)} {tiny.wrap(1)}");
    var ok = true;
    for i in [-40 as i32..40) {
        const r = (i as f64 * 0.37).wrap(1.7);
        ok = ok and r >= 0 and r < 1.7;
    }
    io.println($"{ok}");
}
