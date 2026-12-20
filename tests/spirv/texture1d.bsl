// 1D 纹理（渐变查找表）：片元着色器按标量坐标采样一张 1D 纹理、再按整数下标取像素。
// 单独编：basalt build texture1d.bsl --target=spirv-vulkan（SPIR-V：Dim1D，过 spirv-val）、--target=wgsl-webgpu（WGSL：texture_1d<f32>）
import std.gpu;

const Vec2 = #Vector(2, f32);
const Vec4 = #Vector(4, f32);

@group(0) @binding(0) var lut: gpu.Texture1D(f32) = undefined;
@group(0) @binding(1) var samp: gpu.Sampler() = undefined;

@vertex
pub fn vs(corner: Vec2) Vec2 {
    gpu.position(Vec4{ corner[0], corner[1], 0.0, 1.0 });
    return corner * #splat(Vec2, 0.5) + #splat(Vec2, 0.5);
}

@fragment
pub fn fs(uv: Vec2) Vec4 {
    return gpu.sample(lut, samp, uv[0]) + gpu.load(lut, 3 as i32, 0);
}
