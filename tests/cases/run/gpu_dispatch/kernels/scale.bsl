// 计算核：构建宿主时按 spirv-vulkan 编、嵌进程序（main.bsl 的 #gpu_module）；一个 .spv 里几个入口
import std.gpu;

@kernel(64)
pub fn scale_add(out: gpu.RwBuffer(f32), src: gpu.Buffer(f32)) void {
    const i = gpu.global_id().x;
    out[i] = src[i] * 2.0 + 1.0;
}

// 工作组共享内存 + 屏障：每 64 个一组、组内倒过来
@shared var tile: [64]f32 = undefined;

@kernel(64)
pub fn reverse_tiles(out: gpu.RwBuffer(f32), src: gpu.Buffer(f32)) void {
    const i = gpu.global_id().x;
    const l = gpu.local_id().x;
    tile[l] = src[i];
    gpu.barrier();
    out[i] = tile[63 - l];
}

// 数参数是 push constant：宿主下发时元组里的数按先后排进来（a 是 f32、n 是 u32）；只算前 n 个
@kernel(64)
pub fn axpy(out: gpu.RwBuffer(f32), x: gpu.Buffer(f32), a: f32, n: u32) void {
    const i = gpu.global_id().x;
    if (i < n) out[i] = a * x[i] + out[i];
}

// 结构体元素：@layout(.std430) 的结构体（宿主 main.bsl 里同样写一份，布局一样）
const Vec2 = #Vector(2, f32);

@layout(.std430)
pub const Particle = struct { pos: Vec2, vel: Vec2, mass: f32, id: u32 };

@kernel(64)
pub fn step(ps: gpu.RwBuffer(Particle), dt: f32) void {
    const i = gpu.global_id().x;
    var p = ps[i];
    p.pos = p.pos + p.vel * #splat(Vec2, dt);
    p.id += 1000;
    ps[i] = p;
}

// 原子操作：每个元素按值落进 16 个桶，桶的计数原子地加（&b[i] 只能直接交给 #atomic_*）
@kernel(64)
pub fn histogram(counts: gpu.RwBuffer(u32), src: gpu.Buffer(f32)) void {
    const i = gpu.global_id().x;
    const bucket = (src[i] as u32) % 16;
    _ = #atomic_rmw(&counts[bucket], .add, 1, .relaxed);
}

// 按值传的结构里有数组：几层函数都按值接着往下传，按下标取（后端以前选不出拆碎了的整块拷贝）
const Vec4 = #Vector(4, f32);

@layout(.std430)
pub const Lamps = struct { eye: Vec4, spots: [6]Vec4, tint: [4]Vec4, look: Vec4 };

fn nearest(f: Lamps, x: f32) f32 {
    var most: f32 = 0.0;
    for i in [0 as u32 .. 6) {
        const b = f.spots[i];
        if (b.w <= 0.0) continue;
        const d = x - b.x;
        most = #max(most, b.w - d * d);
    }
    return most;
}

fn lit(f: Lamps, x: f32) f32 {
    var sum: f32 = 0.0;
    for k in [0 as u32 .. 3) {
        const at = x + k as f32;
        if (nearest(f, at) <= 0.0) continue;
        sum += nearest(f, at) * f.tint[k].y + nearest(f, at + 1.0) * f.look.x;
    }
    return sum + f.eye.x;
}

@kernel(64)
pub fn light(out: gpu.RwBuffer(f32), lamps: gpu.Buffer(Lamps)) void {
    const i = gpu.global_id().x;
    const f = lamps[0];
    out[i] = lit(f, i as f32) + lit(f, i as f32 * 0.5);
}
