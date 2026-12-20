// 图形着色器里的整数输入：顶点输入有整数向量（索引、实例号这类），传给片元的整数按 flat 插值（SPIR-V 的 Flat 装饰、WGSL 的 @interpolate(flat)）。
// 单独编：basalt build tests/spirv/ints.bsl --target=spirv-vulkan（过 spirv-val）、--target=wgsl-webgpu
import std.gpu;

const F2 = #Vector(2, f32);
const F4 = #Vector(4, f32);
const U2 = #Vector(2, u32);

pub const Varying = struct { cell: U2, level: u32, uv: F2 };

@vertex
pub fn vs(corner: F2, cell: U2, level: u32) Varying {
    gpu.position(F4{ corner[0], corner[1], 0.0, 1.0 });
    return .{ .cell = cell, .level = level, .uv = corner * #splat(F2, 0.5) + #splat(F2, 0.5) };
}

@fragment
pub fn fs(cell: U2, level: u32, uv: F2) F4 {
    const c = F2{ (cell[0] as f32), (cell[1] as f32) };
    return F4{ c[0] * uv[0], c[1] * uv[1], (level as f32), 1.0 };
}
