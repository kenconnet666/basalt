// 图形着色器（@vertex / @fragment）：顶点着色器按顶点编号出三角形的三个角、传颜色，片元着色器收颜色（单独编：basalt build triangle.bsl --target=spirv-vulkan）
import std.gpu;

const Vec2 = #Vector(2, f32);
const Vec3 = #Vector(3, f32);
const Vec4 = #Vector(4, f32);

pub const Varying = struct { color: Vec3, uv: Vec2 };

@vertex
pub fn vs(corner: Vec2, color: Vec3) Varying {
    gpu.position(Vec4{ corner[0], corner[1], 0.0, 1.0 });
    return .{ .color = color, .uv = corner * #splat(Vec2, 0.5) + #splat(Vec2, 0.5) };
}

@vertex
pub fn vs_index() Varying {
    const i = gpu.vertex_index();
    const x: f32 = if (i == 0) -1.0 else if (i == 1) 3.0 else -1.0;
    const y: f32 = if (i == 0) -1.0 else if (i == 1) -1.0 else 3.0;
    gpu.position(Vec4{ x, y, 0.0, 1.0 });
    return .{ .color = Vec3{ 1.0, 0.0, 0.0 }, .uv = Vec2{ x, y } };
}

@fragment
pub fn fs(color: Vec3, uv: Vec2) Vec4 {
    return Vec4{ color[0] * uv[0], color[1] * uv[1], color[2], 1.0 };
}
