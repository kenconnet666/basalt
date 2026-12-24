// 界面库画圆角矩形的着色器要的几样（2026-12-24 做 Vulkan 后端时踩的）：浮点的 #min / #max（SPIR-V 的后端不认 minimumnum，出 minnum）、
// 结构体里的向量按运行时的下标取分量（整个读出来再取，不走分量的地址）、按实例号读存储缓冲、整数按 flat 传给片元。
// 单独编：basalt build tests/spirv/quad.bsl --target=spirv-vulkan（过 spirv-val）
import std.gpu;

const F2 = #Vector(2, f32);
const F4 = #Vector(4, f32);

@layout(.std430)
pub const Quad = struct { rect: F4, radius: F4, color: F4 };

@group(0) @binding(0) var quads: gpu.Buffer(Quad) = undefined;

pub const Varying = struct { at: F2, index: u32 };

@vertex
pub fn vs() Varying {
    const index = gpu.instance_index();
    const q = quads[index];
    const v = gpu.vertex_index();
    const corner: u32 = if (v < 3) v else 6 - v;
    const x = q.rect[0] + (if (corner == 1 or corner == 3) q.rect[2] else 0.0);
    const y = q.rect[1] + (if (corner >= 2) q.rect[3] else 0.0);
    gpu.position(F4{ x, y, 0.0, 1.0 });
    return .{ .at = F2{ x, y }, .index = index };
}

fn edge(q: Quad, at: F2) f32 {
    const which: u32 = if (at[0] > q.rect[0]) 1 else 0;
    const r = q.radius[which + (if (at[1] > q.rect[1]) 2 else 0)]; // 运行时的下标
    return #max(at[0] - r, at[1] - r);
}

@fragment
pub fn fs(at: F2, index: u32) F4 {
    const q = quads[index];
    const cover = #min(#max(0.5 - edge(q, at), 0.0), 1.0);
    return q.color * #splat(F4, cover);
}
