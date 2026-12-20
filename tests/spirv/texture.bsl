// 纹理和采样器（图形着色器，模块变量 @group @binding，和 uniform 同一套）：片元着色器按 uv 采样一张纹理再乘一个 uniform 里的 tint。
// 单独编：basalt build texture.bsl --target=spirv-vulkan（SPIR-V，过 spirv-val）、--target=wgsl-webgpu（WGSL）
import std.gpu;

const Vec2 = #Vector(2, f32);
const Vec4 = #Vector(4, f32);

pub const Frame = struct { tint: Vec4 };

@group(0) @binding(0) var frame: gpu.Uniform(Frame) = undefined;
@group(0) @binding(1) var tex: gpu.Texture2D(f32) = undefined;
@group(0) @binding(2) var samp: gpu.Sampler() = undefined;

@vertex
pub fn vs(corner: Vec2) Vec2 {
    gpu.position(Vec4{ corner[0], corner[1], 0.0, 1.0 });
    return corner * #splat(Vec2, 0.5) + #splat(Vec2, 0.5);
}

@fragment
pub fn fs(uv: Vec2) Vec4 {
    return gpu.sample(tex, samp, uv) * frame[0].tint;
}

@fragment
pub fn fs_level(uv: Vec2) Vec4 {
    return gpu.sample_level(tex, samp, uv, 0.0);
}
