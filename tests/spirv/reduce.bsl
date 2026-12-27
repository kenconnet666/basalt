// 着色器里把一个向量的几个分量合成一个（#reduce_*）、整个比较：SPIR-V 的后端收拾不了 llvm.vector.reduce.*，三个分量的原来直接崩
// 单独编：basalt build tests/spirv/reduce.bsl --target=spirv-vulkan（过 spirv-val）、--target=wgsl-webgpu
import std.gpu;

const F3 = #Vector(3, f32);
const F4 = #Vector(4, f32);

@vertex
pub fn vs(at: F3) F3 {
    gpu.position(F4{ at.x, at.y, at.z, 1.0 });
    return at;
}

@fragment
pub fn fs(at: F3) F4 {
    const sum = #reduce_add(at * at);
    const inside = #reduce_and(at < F3{ 1.0, 1.0, 1.0 });
    const out = #reduce_or(at < F3{ -1.0, -1.0, -1.0 });
    return F4{ sum, if (inside) 1.0 else 0.0, if (out) 1.0 else 0.0, 1.0 };
}
