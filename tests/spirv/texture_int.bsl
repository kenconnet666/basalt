// 整数纹理（u32 / i32）：只能按整数坐标取像素（gpu.load），不能采样。片元着色器把两张整数纹理的像素转成 f32 输出。
// 单独编：basalt build texture_int.bsl --target=spirv-vulkan（SPIR-V，过 spirv-val）、--target=wgsl-webgpu（WGSL：texture_2d<u32> / texture_2d<i32>）
import std.gpu;

const Vec2 = #Vector(2, f32);
const Vec4 = #Vector(4, f32);
const IVec2 = #Vector(2, i32);

@group(0) @binding(0) var ids: gpu.Texture2D(u32) = undefined;
@group(0) @binding(1) var heights: gpu.Texture2D(i32) = undefined;

@vertex
pub fn vs(corner: Vec2) Vec2 {
    gpu.position(Vec4{ corner[0], corner[1], 0.0, 1.0 });
    return corner;
}

@fragment
pub fn fs(uv: Vec2) Vec4 {
    const p = IVec2{ (uv[0] * 8.0) as i32, (uv[1] * 8.0) as i32 };
    const id = gpu.load(ids, p, 0);
    const h = gpu.load(heights, p, 0);
    return Vec4{ id[0] as f32, h[0] as f32, id[1] as f32, 1.0 };
}
