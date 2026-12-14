// 计算核：构建宿主时按 spirv-vulkan 编、嵌进程序（main.bsl 的 #gpu_module）；一个 .spv 里两个入口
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
