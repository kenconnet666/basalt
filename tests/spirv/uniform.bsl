// 着色器的 uniform 块（模块变量 @group @binding）：顶点着色器按 uniform 里的偏移和缩放摆三角形、片元着色器按 uniform 里的颜色上色。
// 单独编：basalt build uniform.bsl --target=spirv-vulkan（SPIR-V，过 spirv-val）、--target=wgsl-webgpu（WGSL）
import std.gpu;

const Vec2 = #Vector(2, f32);
const Vec4 = #Vector(4, f32);

// std140：成员对齐到 16，结构体大小补到 16 的倍数（所以都用 Vec4）
pub const Frame = struct { offset_scale: Vec4, tint: Vec4 };

@group(0) @binding(0) var frame: gpu.Uniform(Frame) = undefined;

@vertex
pub fn vs(corner: Vec2) Vec4 {
    const f = frame[0];
    gpu.position(Vec4{ corner[0] * f.offset_scale[2] + f.offset_scale[0], corner[1] * f.offset_scale[3] + f.offset_scale[1], 0.0, 1.0 });
    return Vec4{ corner[0], corner[1], 0.0, 1.0 };
}

@fragment
pub fn fs(color: Vec4) Vec4 {
    return color * frame[0].tint;
}
