// 宿主经 Vulkan 在 GPU 上跑计算核（syntax.md 第 19.2 节）：#gpu_module 构建时编、嵌进程序，Device / DeviceBuffer / Kernel 下发、读回结果。
// 本机是 Radeon；Linux 的 CI 上是 Mesa 的 lavapipe（CPU 实现的 Vulkan）。载不到 Vulkan 的机器上跳过（test-cases 认 gpu 标签）
// #tags: gpu
// #output: scale_add ok 0
// #output: reverse_tiles ok 0
// #output: again ok 0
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
    for (src.items, 0..) |*x, i| x.* = i as f32;
    var out = try dev.buffer(f32, n);
    defer out.deinit();
    const groups = [3]u32{ (n / 64) as u32, 1, 1 };

    var scale = try dev.kernel(spv, "scale_add");
    defer scale.deinit();
    try scale.dispatch(.{ out, src }, groups);
    report("scale_add", out.items, |i| (i as f32) * 2 + 1);

    // 同一个 .spv 的另一个入口：组内倒过来（共享内存、屏障）
    var rev = try dev.kernel(spv, "reverse_tiles");
    defer rev.deinit();
    try rev.dispatch(.{ out, src }, groups);
    report("reverse_tiles", out.items, |i| ((i / 64) * 64 + 63 - i % 64) as f32);

    // 再下发一次：管线照用，输入改了结果跟着变（元组里放缓冲的指针也行）
    for (src.items) |*x| x.* += 1;
    try scale.dispatch(.{ &out, &src }, groups);
    report("again", out.items, |i| (i as f32 + 1) * 2 + 1);
}

fn report(name: []const u8, got: []const f32, want: *fn (usize) f32) void {
    var bad: usize = 0;
    for (got, 0..) |x, i| {
        if (x == want(i)) continue;
        if (bad == 0) io.println($"{name}: [{i}] is {x}, want {want(i)}"); // 不对时：第一处
        bad += 1;
    }
    io.println($"{name} {if (bad == 0) "ok" else "wrong"} {bad}");
}
