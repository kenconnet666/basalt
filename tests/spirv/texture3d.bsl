// 3D 纹理和 2D 纹理数组（图形着色器，模块变量 @group @binding，同 texture.bsl）：
// 单独编：basalt build tests/spirv/texture3d.bsl --target=spirv-vulkan（过 spirv-val）、--target=wgsl-webgpu
import std.gpu;

const Vec2 = #Vector(2, f32);
const Vec3 = #Vector(3, f32);
const Vec4 = #Vector(4, f32);

@group(0) @binding(0) var volume: gpu.Texture3D(f32) = undefined;
@group(0) @binding(1) var layers: gpu.Texture2DArray(f32) = undefined;
@group(0) @binding(2) var samp: gpu.Sampler() = undefined;

@vertex
pub fn vs(corner: Vec2) Vec2 {
    gpu.position(Vec4{ corner[0], corner[1], 0.0, 1.0 });
    return corner * #splat(Vec2, 0.5) + #splat(Vec2, 0.5);
}

@fragment
pub fn fs_volume(uv: Vec2) Vec4 {
    return gpu.sample(volume, samp, Vec3{ uv[0], uv[1], 0.25 });
}

@fragment
pub fn fs_layers(uv: Vec2) Vec4 {
    return gpu.sample(layers, samp, Vec3{ uv[0], uv[1], 1.0 });
}

@fragment
pub fn fs_level(uv: Vec2) Vec4 {
    return gpu.sample_level(volume, samp, Vec3{ uv[0], uv[1], 0.5 }, 0.0);
}
