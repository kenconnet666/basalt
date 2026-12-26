// 着色器分在两个文件里，两种元素类型样子一样（都是三个 vec4）：链起来时 LLVM 会把样子一样的具名结构体并成一个，
// 句柄的内建函数名跟着改、撞上就崩——所以句柄里的元素类型不带名字（llvm/emit.bsl 的 unnamed）。
//     basalt build tests/spirv/alike.bsl --target=spirv-vulkan
//     spirv-val --target-env vulkan1.3 basalt-out/bin/spirv-vulkan-debug/alike.spv
import std.gpu;
import .alike_part.{Corner, Place, corners, places, tint_at};

const F4 = #Vector(4, f32);

pub const Seen = struct { color: F4 };

@vertex
pub fn vs() Seen {
    const c: Corner = corners[gpu.vertex_index()];
    const p: Place = places[c.normal.w as u32];
    gpu.position(F4{ dot(p.x, c.at), dot(p.y, c.at), dot(p.z, c.at), 1.0 });
    return .{ .color = tint_at(gpu.vertex_index()) };
}

@fragment
pub fn fs(color: F4) F4 {
    return color;
}

fn dot(a: F4, b: F4) f32 {
    return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
}
