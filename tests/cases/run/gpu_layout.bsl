// GPU 缓冲的布局（syntax.md 第 5 节）：@layout(.std430) / @layout(.std140) 按 GLSL 的规则排，和着色器里的结构体一样，整块拷给 GPU 就对得上。
// Vec3 后面的 f32 接在第 12 个字节（C 的布局里 Vec3 占 16、f32 在 16）；std140 的数组、结构体按 16 对齐
// #output: light 16 align 16, radius at 12, array of 2 is 32
// #output: mixed 144: b 8, c 16, d 28, e 32, m 48, arr 112
// #output: ubo 80: v 16, col 32, w 64
// #output: read 1 2 3 0.5 | set 9 0.25 | const 4 5 6 7
// #release
import std.core.io;

const Vec2 = #Vector(2, f32);
const Vec3 = #Vector(3, f32);
const Vec4 = #Vector(4, f32);
const Mat4 = #Matrix(4, 4, f32);

@layout(.std430)
const Light = struct { pos: Vec3, radius: f32 };

@layout(.std430)
const Mixed = struct { a: f32, b: Vec2, c: Vec3, d: f32, e: Vec4, m: Mat4, arr: [2]Vec4 };

@layout(.std140)
const Ubo = struct { t: f32, v: Vec3, col: [2]Vec4, w: f32 };

const sun = Light{ .pos = Vec3{ 4, 5, 6 }, .radius = 7 };

pub fn main() void {
    io.println($"light {#size_of(Light)} align {#align_of(Light)}, radius at {#offset_of(Light, "radius")}, array of 2 is {#size_of([2]Light)}");
    io.println($"mixed {#size_of(Mixed)}: b {#offset_of(Mixed, "b")}, c {#offset_of(Mixed, "c")}, d {#offset_of(Mixed, "d")}, e {#offset_of(Mixed, "e")}, m {#offset_of(Mixed, "m")}, arr {#offset_of(Mixed, "arr")}");
    io.println($"ubo {#size_of(Ubo)}: v {#offset_of(Ubo, "v")}, col {#offset_of(Ubo, "col")}, w {#offset_of(Ubo, "w")}");
    var lights = [_]Light{ .{ .pos = Vec3{ 1, 2, 3 }, .radius = 0.5 }, sun };
    const l = lights[0];
    lights[1].pos.x = 9;
    lights[1].radius = 0.25;
    io.println($"read {l.pos.x} {l.pos.y} {l.pos.z} {l.radius} | set {lights[1].pos.x} {lights[1].radius} | const {sun.pos.x} {sun.pos.y} {sun.pos.z} {sun.radius}");
}
