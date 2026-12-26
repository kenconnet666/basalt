// alike.bsl 的另一半：绑定、取数的函数
import std.gpu;

const F4 = #Vector(4, f32);

@layout(.std430)
pub const Corner = struct { at: F4, normal: F4, tint: F4 };

@layout(.std430)
pub const Place = struct { x: F4, y: F4, z: F4 };

@group(0) @binding(0) pub var corners: gpu.Buffer(Corner) = undefined;
@group(0) @binding(1) pub var places: gpu.Buffer(Place) = undefined;

pub fn tint_at(i: u32) F4 {
    const c = corners[i];
    return c.tint * places[c.normal.w as u32].x.w;
}
