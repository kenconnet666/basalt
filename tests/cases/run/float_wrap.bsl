// 浮点的取余 x.wrap(by)：落在 [0, by) 里，负的从另一头绕回来，很小的负数不会正好等于 by；x.wrap_signed(by) 落在一半的两边（两个角度差多少）
// #output: 0.5 0.75 0 0
// #output: true
// #output: -10 10 -180 0.5 -0.5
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
    const now: f32 = 350;
    const want: f32 = 340;
    const right: f32 = 540;
    io.println($"{(want - now).wrap_signed(360)} {(now + 20 - now - 10).wrap_signed(360)} {right.wrap_signed(360)} {(c + 0.5).wrap_signed(2)} {(-c - 0.5).wrap_signed(2)}");
}
