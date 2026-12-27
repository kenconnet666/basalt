// 宿主经 Vulkan 在 GPU 上跑计算核（syntax.md 第 19.2 节）：#gpu_module 构建时编、嵌进程序，Device / DeviceBuffer / Kernel 下发、读回结果。
// 本机是 Radeon；Linux 的 CI 上是 Mesa 的 lavapipe（CPU 实现的 Vulkan）。载不到 Vulkan 的机器上跳过（test-cases 认 gpu 标签）
// #tags: gpu
// #output: scale_add ok 0
// #output: reverse_tiles ok 0
// #output: again ok 0
// #output: axpy ok 0
// #output: step ok 0
// #output: histogram ok 0
// #output: light ok 0
// #release
import std.gpu;
import std.io;
import std.core.mem;

const n: usize = 256;
const spv = #gpu_module("kernels/scale.bsl");

pub fn main() !void {
    const a = mem.c_allocator();
    var dev = try gpu.Device.init(a);
    defer dev.deinit();
    var src = try dev.buffer(f32, n);
    defer src.deinit();
    for *x, i in src.items, [0..) { x.* = i as f32; }
    var out = try dev.buffer(f32, n);
    defer out.deinit();
    const groups = [3]u32{ (n / 64) as u32, 1, 1 };

    var scale = try dev.kernel(spv, "scale_add");
    defer scale.deinit();
    try scale.dispatch(.{ out, src }, groups);
    report("scale_add", out.items, |i| => (i as f32) * 2 + 1);

    // 同一个 .spv 的另一个入口：组内倒过来（共享内存、屏障）
    var rev = try dev.kernel(spv, "reverse_tiles");
    defer rev.deinit();
    try rev.dispatch(.{ out, src }, groups);
    report("reverse_tiles", out.items, |i| => ((i / 64) * 64 + 63 - i % 64) as f32);

    // 再下发一次：管线照用，输入改了结果跟着变（元组里放缓冲的指针也行）
    for *x in src.items { x.* += 1; }
    try scale.dispatch(.{ &out, &src }, groups);
    report("again", out.items, |i| => (i as f32 + 1) * 2 + 1);

    // 数参数经 push constant：out = 3 * src + out，只算前 200 个（后面的不动）
    var axpy = try dev.kernel(spv, "axpy");
    defer axpy.deinit();
    try axpy.dispatch(.{ out, src, 3.0 as f32, 200 as u32 }, groups);
    report("axpy", out.items, |i| => if (i < 200) (i as f32 + 1) * 5 + 1 else (i as f32 + 1) * 2 + 1);

    // 结构体元素：粒子按速度挪一步（宿主和计算核两边的 Particle 都是 std430）
    var ps = try dev.buffer(Particle, n);
    defer ps.deinit();
    for *p, i in ps.items, [0..) { p.* = .{ .pos = Vec2{ i as f32, 0 }, .vel = Vec2{ 1, 2 }, .mass = 1, .id = i as u32 }; }
    var step = try dev.kernel(spv, "step");
    defer step.deinit();
    try step.dispatch(.{ ps, 0.5 as f32 }, groups);
    var bad: usize = 0;
    for p, i in ps.items, [0..) {
        if (p.pos.x != i as f32 + 0.5 or p.pos.y != 1 or p.mass != 1 or p.id != (i + 1000) as u32) bad += 1;
    }
    io.println($"step {if (bad == 0) "ok" else "wrong"} {bad}");

    // 原子操作：0..255 按值落进 16 个桶（src 现在是 i + 1），每个桶 16 个
    var counts = try dev.buffer(u32, 16);
    defer counts.deinit();
    for *c in counts.items { c.* = 0; }
    var hist = try dev.kernel(spv, "histogram");
    defer hist.deinit();
    try hist.dispatch(.{ counts, src }, groups);
    var wrong: usize = 0;
    for c in counts.items {
        if (c != 16) wrong += 1;
    }
    io.println($"histogram {if (wrong == 0) "ok" else "wrong"} {wrong}");

    // 结构里有数组、一路按值传：同一个算法在处理器上再算一遍对一对
    var lamps = try dev.buffer(Lamps, 1);
    defer lamps.deinit();
    var f = #zero(Lamps);
    f.eye.x = 0.5;
    f.look.x = 2;
    for *b, i in &f.spots, [0..) { b.* = Vec4{ (i * 40) as f32, 0, 0, if (i == 3) 0 else (i + 1) as f32 * 9 }; }
    for *t, i in &f.tint, [0..) { t.* = Vec4{ 0, (i + 1) as f32, 0, 0 }; }
    lamps.items[0] = f;
    var light = try dev.kernel(spv, "light");
    defer light.deinit();
    try light.dispatch(.{ out, lamps }, groups);
    var off: usize = 0;
    for x, i in out.items, [0..) {
        if (#abs(x - lit(&f, i as f32) - lit(&f, i as f32 * 0.5)) > 0.01) off += 1;
    }
    io.println($"light {if (off == 0) "ok" else "wrong"} {off}");
}

const Vec4 = #Vector(4, f32);

@layout(.std430)
const Lamps = struct { eye: Vec4, spots: [6]Vec4, tint: [4]Vec4, look: Vec4 };

fn nearest(f: *const Lamps, x: f32) f32 {
    var most: f32 = 0;
    for b in f.spots { if (b.w > 0) most = #max(most, b.w - (x - b.x) * (x - b.x)); }
    return most;
}

fn lit(f: *const Lamps, x: f32) f32 {
    var sum = f.eye.x;
    for k in [0 as usize .. 3) {
        const at = x + k as f32;
        if (nearest(f, at) > 0) sum += nearest(f, at) * f.tint[k].y + nearest(f, at + 1) * f.look.x;
    }
    return sum;
}

const Vec2 = #Vector(2, f32);

@layout(.std430)
const Particle = struct { pos: Vec2, vel: Vec2, mass: f32, id: u32 };

fn report(name: []const u8, got: []const f32, want: *fn (usize) f32) void {
    var bad: usize = 0;
    for x, i in got, [0..) {
        if (x == want(i)) continue;
        if (bad == 0) io.println($"{name}: [{i}] is {x}, want {want(i)}"); // 不对时：第一处
        bad += 1;
    }
    io.println($"{name} {if (bad == 0) "ok" else "wrong"} {bad}");
}
