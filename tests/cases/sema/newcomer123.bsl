// 照会用的人写真程序撞出来的（2027-01-01）：显卡做图像处理
fn apart(a: #Vector(4, f32), b: #Vector(4, f32)) f32 {
    return #reduce(.max, #abs(a - b)); // #error(S001): '#reduce_add(v)', '#reduce_max(v)'
}

@kernel(64) // #error(S025): a folder of its own whose package.jsonc says "target": "spirv-vulkan"
pub fn twice(n: u32) void { _ = n; }

pub fn main() void {
    _ = apart(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 5 });
}
