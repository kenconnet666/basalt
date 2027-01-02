// 片元函数的参数照先后接顶点函数的输出（syntax.md 第 19.2 节），不看名字：名字都对得上、先后对不上的当场说
import std.gpu;

const F2 = #Vector(2, f32);
const F3 = #Vector(3, f32);
const F4 = #Vector(4, f32);

pub const Varying = struct { at: F3, normal: F3, corner: u32, uv: F2, leaf: f32 };

@vertex
pub fn mesh_vs(at: F3, normal: F3, uv: F2) Varying {
    gpu.position(F4{ at.x, at.y, at.z, 1 });
    return .{ .at, .normal, .corner = gpu.vertex_index(), .uv, .leaf = 0 };
}

pub const Flat = struct { uv: F2, tint: F3 };

@vertex
pub fn flat_vs(at: F2, uv: F2, tint: F3) Flat {
    gpu.position(F4{ at.x, at.y, 0, 1 });
    return .{ .uv, .tint };
}

@fragment
pub fn whole_fs(at: F3, normal: F3, _corner: u32, uv: F2) F4 { // 前面几样、用不着的前面加下划线：对得上
    return F4{ at.x, normal.y, uv.x, 1 };
}

@fragment
pub fn stale_fs(at: F3, normal: F3, uv: F2) F4 { // #error(S025): 'uv' gets 'corner' of 'mesh_vs': a fragment shader takes what the vertex shader gives in order, not by name ('uv' is number 4 there, and number 3 here)
    return F4{ at.x, normal.y, uv.x, 1 };
}

@fragment
pub fn flat_fs(uv: F2, tint: F3) F4 { return F4{ tint.x, tint.y, uv.x, 1 }; } // 对得上另一个

@fragment
pub fn swapped_fs(tint: F3, uv: F2) F4 { // #error(S025): 'tint' gets 'uv' of 'flat_vs'
    return F4{ tint.x, tint.y, uv.x, 1 };
}

@fragment
pub fn named_fs(spot: F3, facing: F3) F4 { return F4{ spot.x, facing.y, 0, 1 }; } // 名字本来就不一样的：不猜
