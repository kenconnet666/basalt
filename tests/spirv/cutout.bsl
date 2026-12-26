// 镂空的贴图：按两个像素之间差多少选清晰度、从位置求面的朝向，透明的地方不画。
//     basalt build tests/spirv/cutout.bsl --target=spirv-vulkan      （过 spirv-val，有 OpDPdx、OpKill）
//     basalt build tests/spirv/cutout.bsl --target=wgsl-webgpu
import std.gpu;

const F2 = #Vector(2, f32);
const F3 = #Vector(3, f32);
const F4 = #Vector(4, f32);

@group(0) @binding(0) var leaf: gpu.Texture2D(f32) = undefined;
@group(0) @binding(1) var smooth: gpu.Sampler() = undefined;

pub const Varying = struct { uv: F2, at: F3 };

@vertex
pub fn vs() Varying {
    const i = gpu.vertex_index();
    const x: f32 = if (i == 1) 3.0 else -1.0;
    const y: f32 = if (i == 2) 3.0 else -1.0;
    gpu.position(F4{ x, y, 0.0, 1.0 });
    return .{ .uv = F2{ x, y }, .at = F3{ x, y, x * y } };
}

fn cross(a: F3, b: F3) F3 {
    return F3{ a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x };
}

@fragment
pub fn fs(uv: F2, at: F3) F4 {
    const dx = gpu.ddx(uv) * 1024.0;
    const dy = gpu.ddy(uv) * 1024.0;
    const lod = #log2(#max(#max(dx.x * dx.x + dx.y * dx.y, dy.x * dy.x + dy.y * dy.y), 1.0)) * 0.5;
    const c = gpu.sample_level(leaf, smooth, uv, lod);
    if (c.w < 0.5) gpu.discard();
    const n = cross(gpu.ddx(at), gpu.ddy(at));
    const lit = #abs(n.z) / #sqrt(n.x * n.x + n.y * n.y + n.z * n.z + 0.000001);
    return F4{ c.x * lit, c.y * lit, c.z * lit, 1.0 };
}
