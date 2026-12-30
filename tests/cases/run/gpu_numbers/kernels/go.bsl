import std.gpu;
import .numbers.{count, walked, work};

@kernel(64)
pub fn go(out: gpu.RwBuffer(u32), src: gpu.Buffer(i32), n: u32) void {
    const i = gpu.global_id().x;
    if (i < n * count) out[i] = work(i % count, src[i / count], src[(i / count * 7 + 3) % n]);
}

// 两支各写一个缓冲：优化器合成一处写，写哪个缓冲的哪一格是运行时挑的
@kernel(64)
pub fn walk(out: gpu.RwBuffer(u32), other: gpu.RwBuffer(u32), src: gpu.Buffer(i32), n: u32) void {
    const i = gpu.global_id().x;
    const h = walked(i, src[i % n], src[(i + 1) % n]);
    if (i & 8 == 0) out[i ^ 1] = h else other[63 - i] = h;
}

// 往 u32 的缓冲里写小数的位：优化器化成直接写小数，后端不认换着类型的读写
@kernel(64)
pub fn halve(out: gpu.RwBuffer(u32), src: gpu.Buffer(f32)) void {
    const i = gpu.global_id().x;
    out[i] = #bit_cast(u32, src[i] * 0.5);
}

// 结构体、向量当参数（push constant）：各按自己的对齐排；结构体是这里声明的，宿主 import 了用同一个
const F2 = #Vector(2, f32);
const F3 = #Vector(3, f32);

@layout(.std430)
pub const Settings = struct {
    shift: F2,
    scale: f32,
    mode: u32,
    tint: #Vector(4, f32),

    pub fn applied(self: Settings, x: f32) f32 { return (x + self.shift.x) * self.scale + self.tint.w; }
};

@kernel(64)
pub fn settle(out: gpu.RwBuffer(f32), many: u32, how: Settings, dir: F3, last: i32) void {
    const i = gpu.global_id().x;
    if (i >= many) return;
    const x = how.applied(i as f32);
    out[i] = if (how.mode == 2) x * dir.y + dir.z else last as f32;
}
