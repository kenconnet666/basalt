//*
GPU 的计算核（syntax.md 第 19.2 节，用户 2026-12-14 定做 SPIR-V 计算核）：写在单独的模块里、--target=spirv-vulkan 编成 .spv，
宿主构建时经 #gpu_module("k.bsl") 编好嵌进程序、经 Vulkan 下发（host.bsl 的 Device / Buffer / Kernel）。这里是计算核里用的：存储缓冲的类型、线程号、屏障。

    import std.gpu;

    @shared var tile: [64]f32 = undefined;                       // 工作组共享（Workgroup）

    @kernel(64)
    pub fn reverse_scale(out: gpu.RwBuffer(f32), src: gpu.Buffer(f32)) void {
        const i = gpu.global_id().x;
        const l = gpu.local_id().x;
        tile[l] = src[i];
        gpu.barrier();
        out[i] = tile[63 - l] * 2;
    }

缓冲参数按先后是描述符集 0 的绑定 0、1、2……；b[i] 读写一个元素（不能取地址：Vulkan 的 SPIR-V 是逻辑寻址）。
缓冲的长度还取不到（LLVM 23 的 SPIR-V 后端不出 OpArrayLength），下发的大小正好是元素个数的倍数，或者把个数当参数传。
*//

// 只读的存储缓冲（描述符的类型 STORAGE_BUFFER）：元素是数、向量、数组、@layout(.std430) / .scalar 的结构体
pub fn Buffer(T: type) type {
    return #GpuBuffer(T, false);
}

// 能读能写的存储缓冲
pub fn RwBuffer(T: type) type {
    return #GpuBuffer(T, true);
}

// 纹理和采样器（图形着色器，模块变量，和 uniform 同一套写法）：
//   @group(0) @binding(1) var tex: gpu.Texture2D(f32) = undefined;
//   @group(0) @binding(2) var samp: gpu.Sampler() = undefined;     … gpu.sample(tex, samp, uv)
pub fn Texture2D(T: type) type {
    return #GpuTexture(T);
}

/// 3D 纹理：坐标是 #Vector(3, f32)
pub fn Texture3D(T: type) type {
    return #GpuTexture(T, 1);
}

/// 立方体纹理：坐标是方向（vec3<f32>，不用归一化），只能采样（SPIR-V 的 OpImageFetch、WGSL 的 textureLoad 都不认立方体）
pub fn TextureCube(T: type) type {
    return #GpuTexture(T, 4);
}

/// 1D 纹理：坐标是标量（f32；load 是 i32）
pub fn Texture1D(T: type) type {
    return #GpuTexture(T, 3);
}

/// 2D 纹理数组：坐标是 #Vector(3, f32)，第三个分量是层
pub fn Texture2DArray(T: type) type {
    return #GpuTexture(T, 2);
}

pub fn Sampler() type {
    return #GpuSampler();
}

/// 光线打中了什么：t 是离多远（负的是没打中），u、v 是重心坐标（第二、第三个顶点各占几成，精细到六万五千分之一），
/// triangle 是实例的自定义号 + 图元号，tag 是实例另外带的一个号（加速结构里写在“着色器表偏移”那 24 位，光线查询用不着它，拿来带话：是哪个物件）
pub const Hit = struct { t: f32, u: f32, v: f32, triangle: u32, tag: u32 };

// 编译器补体的两个（selfhost/llvm/spirv_rays.bsl）：第一个实参是加速结构的绑定号
extern fn bs_ray_closest(
    slot: u32, ox: f32, oy: f32, oz: f32, near: f32, dx: f32, dy: f32, dz: f32, far: f32
) #Vector(4, f32);
extern fn bs_ray_any(slot: u32, ox: f32, oy: f32, oz: f32, near: f32, dx: f32, dy: f32, dz: f32, far: f32) f32;

/// 从 from 往 way 射一条光线，最先打中的是什么（VK_KHR_ray_query，显卡的光追硬件）。加速结构绑在描述符集 0 的第 slot 号；
/// near、far 按 way 的长度算（way 是单位长的就是距离）。只有 Vulkan 的 SPIR-V 有；一个模块里只能用一个 slot
@inline(.always)
pub fn trace(comptime slot: u32, from: #Vector(3, f32), way: #Vector(3, f32), near: f32, far: f32) Hit {
    const h = bs_ray_closest(slot, from.x, from.y, from.z, near, way.x, way.y, way.z, far);
    const uv = #bit_cast(u32, h.y);
    return .{
        .t = h.x, .u = (uv & 0xffff) as f32 / 65535.0, .v = (uv >> 16) as f32 / 65535.0,
        .triangle = #bit_cast(u32, h.w),
        .tag = #bit_cast(u32, h.z)
    };
}

/// 中间有没有东西挡着（影子、遮挡）：碰到头一个就停，比 trace 快
@inline(.always)
pub fn blocked(comptime slot: u32, from: #Vector(3, f32), way: #Vector(3, f32), near: f32, far: f32) bool {
    return bs_ray_any(slot, from.x, from.y, from.z, near, way.x, way.y, way.z, far) > 0.5;
}

// 采样：隐式 LOD（@fragment 里），uv 是 0..1 的纹理坐标；结果是 RGBA
@inline(.always)
pub fn sample(tex: $Tex, samp: $S, uv: $C) #Vector(4, f32) {
    return #gpu_sample(tex, samp, uv);
}

// 指定 LOD 的采样（@vertex 里也能用）
@inline(.always)
pub fn sample_level(tex: $Tex, samp: $S, uv: $C, lod: f32) #Vector(4, f32) {
    return #gpu_sample_level(tex, samp, uv, lod);
}

// 按整数坐标取一个像素（不用采样器、不插值；计算着色器里常用）：coord 是 #Vector(2, i32)（3D 和 2D 数组是 #Vector(3, i32)），lod 是 mip 层
@inline(.always)
pub fn load(tex: $Tex, coord: $C, lod: i32) #Vector(4, #elem(Tex)) {
    return #gpu_load(tex, coord, lod);
}

// 着色器的 uniform 块（模块变量，按 std140 的布局：成员对齐到 16、结构体大小补到 16 的倍数）：只读、就一个 T，下标 0 取它：
//   @group(0) @binding(0) var camera: gpu.Uniform(Camera) = undefined;     … camera[0].view
pub fn Uniform(T: type) type {
    return #GpuBuffer(T, false, true);
}

// 这个线程在整个下发里的编号（SPIR-V 的 GlobalInvocationId）
@inline(.always)
pub fn global_id() #Vector(3, u32) {
    return #gpu_id(.global);
}

// 在工作组里的编号（LocalInvocationId）
@inline(.always)
pub fn local_id() #Vector(3, u32) {
    return #gpu_id(.local);
}

// 工作组的编号（WorkgroupId）
@inline(.always)
pub fn group_id() #Vector(3, u32) {
    return #gpu_id(.group);
}

// 一共下发了几个工作组（NumWorkgroups）
@inline(.always)
pub fn num_groups() #Vector(3, u32) {
    return #gpu_id(.groups);
}

// 工作组里的线程都到这里才往下走，之前对共享内存（@shared）的写都看得见（同 HLSL 的 GroupMemoryBarrierWithGroupSync）
@inline(.always)
pub fn barrier() void {
    #gpu_barrier();
}

// 图形着色器（@vertex / @fragment，syntax.md 第 19.2 节）：@vertex 里的顶点编号、实例编号，@fragment 里的窗口坐标，@vertex 写的裁剪空间位置
@inline(.always)
pub fn vertex_index() u32 {
    return #gpu_vertex_index();
}

@inline(.always)
pub fn instance_index() u32 {
    return #gpu_instance_index();
}

@inline(.always)
pub fn frag_coord() #Vector(4, f32) {
    return #gpu_frag_coord();
}

// x 在右边、下边那个像素上差多少（@fragment 里；四个像素一组算的，贴图选清晰度、从位置求面的朝向时用）：x 是 f32 或者它的向量
@inline(.always)
pub fn ddx(x: $T) T {
    return #gpu_ddx(x);
}

@inline(.always)
pub fn ddy(x: $T) T {
    return #gpu_ddy(x);
}

// 这个像素不画了（@fragment 里）：颜色、深度都不写（镂空的叶子、头发）。SPIR-V 上到这里就结束，WebGPU 上后面的照样跑完、返回什么都不算
@inline(.always)
pub fn discard() void {
    #gpu_discard();
}

@inline(.always)
pub fn position(v: #Vector(4, f32)) void {
    #gpu_set_position(v);
}

// 宿主那边（载 Vulkan、缓冲、下发）：host.bsl
pub import .host.{Device, DeviceBuffer, Kernel};
// AMD 的 GPU 经 HIP（hip.bsl）：同样的写法，缓冲、计算核另外的类型
import .hip;
pub const HipDevice = hip.Device;
pub fn HipBuffer(T: type) type {
    return hip.DeviceBuffer(T);
}
pub const HipKernel = hip.Kernel;
