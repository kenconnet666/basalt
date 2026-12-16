// 宿主经 Vulkan 在 GPU 上跑计算核（syntax.md 第 19.2 节）：#gpu_module 构建时编、嵌进程序，Device / DeviceBuffer / Kernel 下发、读回结果。
// 本机是 Radeon；Linux 的 CI 上是 Mesa 的 lavapipe（CPU 实现的 Vulkan）。载不到 Vulkan 的机器上跳过（test-cases 认 gpu 标签）
// #tags: gpu
// #output: scale_add ok 0
// #output: reverse_tiles ok 0
// #output: again ok 0
// #output: axpy ok 0
// #output: step ok 0
// #output: histogram ok 0
// #release
import std.gpu;
import std.io;
import std.core.mem;

const n: usize = 256;
const spv = #gpu_module("kernels/scale.bsl");

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var dev = gpu.Device.init(a) catch |err| return err;
    var src = dev.buffer(f32, n) catch |err| { dev.deinit(); return err; };
    for *x, i in src.items, [0..) { x.* = i as f32; }
    var out = dev.buffer(f32, n) catch |err| { src.deinit(); dev.deinit(); return err; };
    const groups = [3]u32{ (n / 64) as u32, 1, 1 };

    var scale = dev.kernel(spv, "scale_add") catch |err| { out.deinit(); src.deinit(); dev.deinit(); return err; };
    scale.dispatch(.{ out, src }, groups) catch |err| { scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    report("scale_add", out.items, |i| => (i as f32) * 2 + 1);

    // 同一个 .spv 的另一个入口：组内倒过来（共享内存、屏障）
    var rev = dev.kernel(spv, "reverse_tiles") catch |err| { scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    rev.dispatch(.{ out, src }, groups) catch |err| { rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    report("reverse_tiles", out.items, |i| => ((i / 64) * 64 + 63 - i % 64) as f32);

    // 再下发一次：管线照用，输入改了结果跟着变（元组里放缓冲的指针也行）
    for *x in src.items { x.* += 1; }
    scale.dispatch(.{ &out, &src }, groups) catch |err| { rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    report("again", out.items, |i| => (i as f32 + 1) * 2 + 1);

    // 数参数经 push constant：out = 3 * src + out，只算前 200 个（后面的不动）
    var axpy = dev.kernel(spv, "axpy") catch |err| { rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    axpy.dispatch(.{ out, src, 3.0 as f32, 200 as u32 }, groups) catch |err| { axpy.deinit(); rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    report("axpy", out.items, |i| => if (i < 200) (i as f32 + 1) * 5 + 1 else (i as f32 + 1) * 2 + 1);

    // 结构体元素：粒子按速度挪一步（宿主和计算核两边的 Particle 都是 std430）
    var ps = dev.buffer(Particle, n) catch |err| { axpy.deinit(); rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    for *p, i in ps.items, [0..) { p.* = .{ .pos = Vec2{ i as f32, 0 }, .vel = Vec2{ 1, 2 }, .mass = 1, .id = i as u32 }; }
    var step = dev.kernel(spv, "step") catch |err| { ps.deinit(); axpy.deinit(); rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    step.dispatch(.{ ps, 0.5 as f32 }, groups) catch |err| { step.deinit(); ps.deinit(); axpy.deinit(); rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    var bad: usize = 0;
    for p, i in ps.items, [0..) {
        if (p.pos.x != i as f32 + 0.5 or p.pos.y != 1 or p.mass != 1 or p.id != (i + 1000) as u32) bad += 1;
    }
    io.println($"step {if (bad == 0) "ok" else "wrong"} {bad}");

    // 原子操作：0..255 按值落进 16 个桶（src 现在是 i + 1），每个桶 16 个
    var counts = dev.buffer(u32, 16) catch |err| { step.deinit(); ps.deinit(); axpy.deinit(); rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    for *c in counts.items { c.* = 0; }
    var hist = dev.kernel(spv, "histogram") catch |err| { counts.deinit(); step.deinit(); ps.deinit(); axpy.deinit(); rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    hist.dispatch(.{ counts, src }, groups) catch |err| { hist.deinit(); counts.deinit(); step.deinit(); ps.deinit(); axpy.deinit(); rev.deinit(); scale.deinit(); out.deinit(); src.deinit(); dev.deinit(); return err; };
    var wrong: usize = 0;
    for c in counts.items {
        if (c != 16) wrong += 1;
    }
    io.println($"histogram {if (wrong == 0) "ok" else "wrong"} {wrong}");
    hist.deinit();
    counts.deinit();
    step.deinit();
    ps.deinit();
    axpy.deinit();
    rev.deinit();
    scale.deinit();
    out.deinit();
    src.deinit();
    dev.deinit();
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
