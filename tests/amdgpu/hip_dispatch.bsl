// AMD 的 GPU 经 std.gpu 的 HIP 宿主（std/gpu/hip.bsl）下发计算核（要真卡，不进 CI）：#gpu_module 按 amdgcn-amdhsa 编出 .hsaco 嵌进程序，
// 设备、缓冲、计算核、下发都是 std.gpu 的；对 scale_add（out[i] = src[i] * 2 + 1）、axpy（数参数）、反转每 64 个一组（共享内存加屏障）。在仓库根目录：
//   basalt run tests/amdgpu/hip_dispatch.bsl
import std.io;
import std.heap;
import std.gpu;

const kernels = #gpu_module("../cases/run/gpu_dispatch/kernels/scale.bsl", "amdgcn-amdhsa");

const n = 256;

pub fn main() !void {
    const a = heap.gpa();
    var dev = gpu.HipDevice.init(a) catch |err| {
        io.println($"skip: {err}"); // 没有 HIP 运行时、没有 AMD 的 GPU：不算错
        return;
    };
    defer dev.deinit();
    var src = try dev.buffer(f32, n);
    io.println($"unified memory: {src.managed}");
    defer src.deinit();
    var out = try dev.buffer(f32, n);
    defer out.deinit();
    for *x, i in src.items, [0..) { x.* = i as f32; }

    var scale = try dev.kernel(kernels, "scale_add", .{ 64, 1, 1 });
    defer scale.deinit();
    try scale.dispatch(.{ out, src }, .{ n / 64, 1, 1 });
    var ok = true;
    for v, i in out.items, [0..) { if (v != (i as f32) * 2 + 1) ok = false; }
    io.println($"scale_add {if (ok) "ok" else "wrong"}");

    // 数参数：axpy 的 a、n（out 是进也是出）
    for *x in out.items { x.* = 10; }
    var axpy = try dev.kernel(kernels, "axpy", .{ 64, 1, 1 });
    defer axpy.deinit();
    try axpy.dispatch(.{ out, src, 3.0 as f32, 200 as u32 }, .{ n / 64, 1, 1 });
    ok = true;
    for v, i in out.items, [0..) {
        const want: f32 = if (i < 200) 3 * (i as f32) + 10 else 10;
        if (v != want) ok = false;
    }
    io.println($"axpy {if (ok) "ok" else "wrong"}");

    // 共享内存 + 屏障：每 64 个一组、组内倒过来
    var rev = try dev.kernel(kernels, "reverse_tiles", .{ 64, 1, 1 });
    defer rev.deinit();
    try rev.dispatch(.{ out, src }, .{ n / 64, 1, 1 });
    ok = true;
    for v, i in out.items, [0..) {
        const base = i / 64 * 64;
        if (v != ((base + 63 - (i - base)) as f32)) ok = false;
    }
    io.println($"reverse_tiles {if (ok) "ok" else "wrong"}");

    // 异步：两次下发排进同一个流（先 scale_add 把 src 变成 2i+1 写进 mid，再 reverse_tiles 把 mid 组内倒过来写进 out），一次 wait 等完成
    if (src.managed) {
        var mid = try dev.buffer(f32, n);
        defer mid.deinit();
        try scale.dispatch_async(.{ mid, src }, .{ n / 64, 1, 1 });
        try rev.dispatch_async(.{ out, mid }, .{ n / 64, 1, 1 });
        try dev.wait();
        ok = true;
        for v, i in out.items, [0..) {
            const tile = i / 64 * 64;
            const j = tile + (63 - (i - tile));
            if (v != (j as f32) * 2 + 1) ok = false;
        }
        io.println($"async {if (ok) "ok" else "wrong"}");
    }
}
