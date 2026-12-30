import std.gpu;

@layout(.std430)
pub const Settings = struct { radius: u32, amount: f32 };

@shared var tile: [64]f32 = undefined;
@group(0) @binding(3) var look: gpu.Uniform(Settings) = undefined;

pub fn weight(x: f32, s: Settings) f32 { return x * s.amount; }

@kernel(64)
pub fn blur(out: gpu.RwBuffer(f32), s: Settings) void {
    const i = gpu.global_id().x;
    tile[gpu.local_id().x] = look.amount;
    out[i] = weight(tile[0], s);
}
