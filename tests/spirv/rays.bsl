// 光线查询：后端没有这几条指令，出完以后补上体（selfhost/llvm/spirv/rays.bsl）。出来的模块要过 spirv-val、声明 RayQueryKHR 的能力、
// 不再有外部函数；加速结构进了用到它的那个入口的接口。
//     basalt build tests/spirv/rays.bsl --target=spirv-vulkan
//     spirv-val --target-env vulkan1.3 basalt-out/bin/spirv-vulkan-debug/rays.spv
import std.gpu;

const F2 = #Vector(2, f32);
const F3 = #Vector(3, f32);
const F4 = #Vector(4, f32);

@group(0) @binding(0) var normals: gpu.Buffer(F4) = undefined;

pub const Spot = struct { uv: F2 };

@vertex
pub fn vs() Spot {
    const i = gpu.vertex_index();
    const x: f32 = if (i == 1) 3.0 else -1.0;
    const y: f32 = if (i == 2) 3.0 else -1.0;
    gpu.position(F4{ x, y, 0.0, 1.0 });
    return .{ .uv = F2{ x, y } };
}

@fragment
pub fn fs(uv: F2) F4 {
    const from = F3{ 0.0, 0.0, 0.0 };
    const hit = gpu.trace(7, from, F3{ uv.x, uv.y, 1.0 }, 0.01, 1000.0);
    if (hit.t < 0.0) return F4{ 0.0, 0.0, 0.0, 1.0 };
    const n = normals[hit.triangle];
    const at = F3{ uv.x * hit.t, uv.y * hit.t, hit.t };
    const lit: f32 = if (gpu.blocked(7, at, F3{ 0.0, 1.0, 0.0 }, 0.01, 500.0)) 0.2 else 1.0;
    return F4{ n.x * lit, n.y * lit, hit.u + hit.v, hit.tag as f32 };
}
