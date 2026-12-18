// AMD 的 GPU 的冒烟测试（要真卡，不进 CI）：载显卡驱动带的 HIP 运行时 amdhip64_7.dll，装 --target=amdgcn-amdhsa 编出的 .hsaco，
// 派 scale_add（out[i] = src[i] * 2 + 1），拷回来对。在仓库根目录：
//   basalt build tests/cases/run/gpu_dispatch/kernels/scale.bsl --target=amdgcn-amdhsa --out-dir=basalt-out/amd-out
//   basalt run tests/amdgpu/hip_smoke.bsl
import std.io;
import std.sys;
import std.heap;

const n = 256;

pub fn main() !void {
    const a = heap.gpa();
    const path = "basalt-out/amd-out/bin/amdgcn-amdhsa-debug/gpu_dispatch_kernels.scale.hsaco";
    const image = try io.read_file(io.blocking(), a, path);
    var lib = try sys.Library.open("amdhip64_7.dll");
    defer lib.deinit();
    const init = try lib.require(*fn (u32) i32, "hipInit");
    const load = try lib.require(*fn (*?*anyopaque, *const anyopaque) i32, "hipModuleLoadData");
    const get_fn = try lib.require(*fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) i32, "hipModuleGetFunction");
    const malloc = try lib.require(*fn (*?*anyopaque, usize) i32, "hipMalloc");
    const memcpy = try lib.require(*fn (?*anyopaque, ?*const anyopaque, usize, i32) i32, "hipMemcpy");
    const launch = try lib.require(*fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, ?[*]?*anyopaque, ?[*]?*anyopaque) i32, "hipModuleLaunchKernel");
    const sync = try lib.require(*fn () i32, "hipDeviceSynchronize");
    io.println($"hipInit {init(0)}");
    var module: ?*anyopaque = null;
    io.println($"hipModuleLoadData {load(&module, image.ptr as *const anyopaque)}");
    var func: ?*anyopaque = null;
    io.println($"hipModuleGetFunction {get_fn(&func, module, "scale_add")}");
    var src: [n]f32 = undefined;
    for *x, i in &src, [0..) { x.* = i as f32; }
    var dsrc: ?*anyopaque = null;
    var dout: ?*anyopaque = null;
    _ = malloc(&dsrc, n * 4);
    _ = malloc(&dout, n * 4);
    _ = memcpy(dsrc, &src, n * 4, 1); // hipMemcpyHostToDevice
    var params = [_]?*anyopaque{ (&dout) as *anyopaque, (&dsrc) as *anyopaque };
    io.println($"hipModuleLaunchKernel {launch(func, n / 64, 1, 1, 64, 1, 1, 0, null, &params, null)}");
    io.println($"hipDeviceSynchronize {sync()}");
    var out: [n]f32 = undefined;
    _ = memcpy(&out, dout, n * 4, 2); // hipMemcpyDeviceToHost
    var bad: u32 = 0;
    for x, i in out, [0..) {
        if (x != (i as f32) * 2.0 + 1.0) bad += 1;
    }
    io.println($"out[0] {out[0]} out[5] {out[5]} out[255] {out[255]} mismatches {bad}");
}
