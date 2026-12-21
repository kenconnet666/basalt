// 立方体纹理（环境贴图）：片元着色器按方向向量采样；立方体不能 gpu.load。
// 单独编：basalt build texture_cube.bsl --target=spirv-vulkan（SPIR-V：DimCube，过 spirv-val）、--target=wgsl-webgpu（WGSL：texture_cube<f32>）
import std.gpu;

const Vec3 = #Vector(3, f32);
const Vec2 = #Vector(2, f32);
const Vec4 = #Vector(4, f32);

@group(0) @binding(0) var env: gpu.TextureCube(f32) = undefined;
@group(0) @binding(1) var samp: gpu.Sampler() = undefined;

@vertex
pub fn vs(corner: Vec2) Vec3 {
    gpu.position(Vec4{ corner[0], corner[1], 0.0, 1.0 });
    return Vec3{ corner[0], corner[1], 1.0 };
}

@fragment
pub fn fs(dir: Vec3) Vec4 {
    return gpu.sample(env, samp, dir);
}
