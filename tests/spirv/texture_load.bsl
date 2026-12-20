// 纹理按整数坐标取像素（OpImageFetch / textureLoad，不用采样器）：片元着色器按窗口坐标取一张纹理的像素，再取第 1 级 mip 的。
// 单独编：basalt build texture_load.bsl --target=spirv-vulkan（SPIR-V，过 spirv-val）、--target=wgsl-webgpu（WGSL）
import std.gpu;

const Vec2 = #Vector(2, f32);
const Vec4 = #Vector(4, f32);
const IVec2 = #Vector(2, i32);

@group(0) @binding(0) var tex: gpu.Texture2D(f32) = undefined;

@vertex
pub fn vs(corner: Vec2) Vec2 {
    gpu.position(Vec4{ corner[0], corner[1], 0.0, 1.0 });
    return corner;
}

@fragment
pub fn fs(uv: Vec2) Vec4 {
    const p = IVec2{ (uv[0] * 8.0) as i32, (uv[1] * 8.0) as i32 };
    return gpu.load(tex, p, 0) + gpu.load(tex, IVec2{ p[0] / 2, p[1] / 2 }, 1);
}
