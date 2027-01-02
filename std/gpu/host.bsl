//*
宿主那边：经 Vulkan 1.3 在 GPU 上跑计算核（syntax.md 第 19.2 节，用户 2026-12-14 定构建时编、嵌进程序）。

    var dev = try gpu.Device.init(a);
    // 用完后调用 dev.deinit()，提前返回也要释放。
    var src = try dev.buffer(f32, n);
    // 用完后调用 src.deinit()，提前返回也要释放。
    for *x, i in src.items, [0..) { x.* = i as f32; }
    var out = try dev.buffer(f32, n);
    // 用完后调用 out.deinit()，提前返回也要释放。
    var k = try dev.kernel(#gpu_module("kernels.bsl"), "reverse_scale");
    // 用完后调用 k.deinit()，提前返回也要释放。
    try k.dispatch(.{ out, src, 2.0 as f32 }, .{ n / 64, 1, 1 });   // 缓冲按先后绑定、数按先后进 push constant；下发、等完
    // out.items 里就是结果

- 设备：第一个有计算队列的 GPU（Windows 的 vulkan-1.dll、Linux 的 libvulkan.so.1 运行时载；载不到是 error.no_vulkan，没有 GPU 是 error.no_gpu——
  有加载器、没有驱动的也是：GitHub 的 Windows 机器就是这样）。
- 缓冲：宿主看得见、不用刷新（HOST_VISIBLE | HOST_COHERENT）的内存，映射成 items（切片），宿主直接读写。平时放在主存里有缓存的那种：
  两边读写都不慢；只有计算核来回用的（中间结果）放到显存里：'dev.buffer(T, n, .local)'——宿主写进去还快，读出来每秒只有几百 MB。
- 计算核：.spv 的字节（#gpu_module 给的）和入口的名字（@kernel 的函数名）；管线在第一次下发时按缓冲的个数建（描述符集 0 的
  绑定 0、1……，同计算核那边参数的先后），以后照用。下发一次等一次（录命令、交给队列、等栅栏）。
- 下发的参数是元组，元素按类型分：缓冲（或者缓冲的指针）按先后绑定到描述符集 0 的绑定 0、1……；32 / 64 位的数按先后排进
  push constant（各按自己的对齐，同计算核那边的块；一共不过 128 字节，Vulkan 保证的最小值）。和计算核的参数对上靠先后（不查）。
- 还没有的：异步下发、多个队列。
*//

import builtin;
import std.core.mem;
import std.core.c;
import std.sys;
import .vulkan as vk;

// 一次下发最多绑几个缓冲（描述符池按它建）
const max_bindings: u32 = 16;
// push constant 最多几个字节：Vulkan 保证的 maxPushConstantsSize 的最小值；管线布局都按它声明（计算核用到的是它的前面一段）
const max_push: u32 = 128;

fn check(r: vk.Result) !void {
    if (r != vk.success) return error.vulkan;
}

pub const Device = struct {
    a: mem.Allocator,
    f: vk.Fns,
    instance: vk.Handle = null,
    physical: vk.Handle = null,
    device: vk.Handle = null,
    queue: vk.Handle = null,
    family: u32 = 0,
    memory: vk.PhysicalDeviceMemoryProperties = undefined,
    commands: u64 = 0, // 命令池
    cmd: vk.Handle = null, // 一个命令缓冲，每次下发重新录
    fence: u64 = 0,
    descriptors: u64 = 0, // 描述符池：一个集、至多 max_bindings 个存储缓冲，每次下发重置

    pub fn init(a: mem.Allocator) !Device {
        const name = if (builtin.os == .windows) "vulkan-1.dll"
            else if (builtin.os == .macos) "libvulkan.1.dylib"
            else "libvulkan.so.1";
        // 载了就不卸：加载器还载着显卡的驱动，驱动自己起的线程不一定退干净了，卸掉就是去执行不在了的代码（volk、wgpu 也不卸）
        @allow(.deinit)
        const lib = sys.Library.open(name) catch return error.no_vulkan;
        const f = vk.Fns.load(&lib) ?? return error.no_vulkan;
        var d = Device{ .a, .f };
        errdefer d.deinit();
        const app = vk.ApplicationInfo{ .application_name = "basalt", .engine_name = "basalt" };
        const r = f.create_instance(&.{ .application_info = &app }, null, &d.instance);
        if (r == vk.error_incompatible_driver or r == vk.error_initialization_failed) return error.no_gpu; // 有加载器、没有驱动
        try check(r);
        try d.pick();
        f.get_physical_device_memory_properties(d.physical, &d.memory);
        const priority: f32 = 1;
        const queue_info = vk.DeviceQueueCreateInfo{
            .queue_family_index = d.family,
            .queue_priorities = (&priority) as [*]const f32
        };
        // 计算核里的 i64、f16、i8……要建设备时先说要用（没说的照用，有的驱动不管、有的编不了管线）：这张卡会的都打开
        var v12 = vk.Features12{};
        var v11 = vk.Features11{ .next = &v12 };
        var can = vk.Features{ .next = &v11 };
        var about: vk.PhysicalDeviceProperties = undefined;
        f.get_physical_device_properties(d.physical, &about);
        const known = about.api_version >= vk.api_version_1_2; // 这几个结构体是 1.2 才有的
        if (known) {
            f.get_physical_device_features2(d.physical, &can);
            keep(&can.on, &vk.Features.numbers);
            keep(&v11.on, &vk.Features11.numbers);
            keep(&v12.on, &vk.Features12.numbers);
        }
        try check(f.create_device(
            d.physical,
            &.{
                .next = if (known) &can else null,
                .queue_create_infos = (&queue_info) as [*]const vk.DeviceQueueCreateInfo
            },
            null,
            &d.device
        ));
        f.get_device_queue(d.device, d.family, 0, &d.queue);
        try check(f.create_command_pool(d.device, &.{ .queue_family_index = d.family }, null, &d.commands));
        try check(f.allocate_command_buffers(d.device, &.{ .command_pool = d.commands }, &d.cmd));
        try check(f.create_fence(d.device, &.{}, null, &d.fence));
        const sizes = vk.DescriptorPoolSize{ .descriptor_count = max_bindings };
        try check(f.create_descriptor_pool(
            d.device,
            &.{ .max_sets = 1, .pool_sizes = (&sizes) as [*]const vk.DescriptorPoolSize },
            null,
            &d.descriptors
        ));
        return d;
    }

    // 第一个有计算队列的物理设备
    fn pick(self: *Device) !void {
        var n: u32 = 16;
        var devices: [16]vk.Handle = undefined;
        const r = self.f.enumerate_physical_devices(self.instance, &n, &devices);
        if (r != vk.success and r != vk.incomplete) return error.vulkan; // incomplete：多于 16 个，看前 16 个
        for pd in devices[0..n] {
            var qn: u32 = 32;
            var families: [32]vk.QueueFamilyProperties = undefined;
            self.f.get_physical_device_queue_family_properties(pd, &qn, &families);
            for q, i in families[0..qn], [0..) {
                if (q.queue_flags & vk.queue_compute != 0) {
                    self.physical = pd;
                    self.family = i as u32;
                    return;
                }
            }
        }
        return error.no_gpu;
    }

    pub fn deinit(self: *Device) void {
        const f = &self.f;
        if (self.device != null) {
            if (self.descriptors != 0) f.destroy_descriptor_pool(self.device, self.descriptors, null);
            if (self.fence != 0) f.destroy_fence(self.device, self.fence, null);
            if (self.commands != 0) f.destroy_command_pool(self.device, self.commands, null); // 命令缓冲跟着放
            f.destroy_device(self.device, null);
        }
        if (self.instance != null) f.destroy_instance(self.instance, null);
        self.* = undefined;
    }

    /// n 个 T 的存储缓冲（宿主看得见：items 直接读写；内容没初始化）。where 是放在哪
    pub fn buffer(self: *Device, T: type, n: usize, where: Where = .shared) !DeviceBuffer(T) {
        const f = &self.f;
        const size: u64 = #max(n * #size_of(T), 4) as u64;
        var b = DeviceBuffer(T){ .dev = self, .handle = 0, .memory = 0, .items = &.{} };
        errdefer b.deinit();
        try check(f.create_buffer(self.device, &.{ .size, .usage = vk.buffer_usage_storage }, null, &b.handle));
        var req = vk.MemoryRequirements{};
        f.get_buffer_memory_requirements(self.device, b.handle, &req);
        // 只要看得见的话，头一个多半没有缓存（2027-01-01：RX 9070 上读 8 MB 要 27 ms）。显存放不下（没开 Resizable BAR 的
        // 只露出 256 MB）、没有想要的那种，退到看得见的就行
        const want = vk.memory_host_visible | vk.memory_host_coherent;
        const better = if (where == .local) vk.memory_device_local else vk.memory_host_cached;
        for flags in [_]u32{ want | better, want } {
            const kind = self.memory_type(req.memory_type_bits, flags) ?? continue;
            const r = f.allocate_memory(
                self.device, &.{ .allocation_size = req.size, .memory_type_index = kind }, null, &b.memory
            );
            if (r == 0) break;
            b.memory = 0;
        }
        if (b.memory == 0) return error.out_of_memory;
        try check(f.bind_buffer_memory(self.device, b.handle, b.memory, 0));
        var mapped: ?*anyopaque = null;
        try check(f.map_memory(self.device, b.memory, 0, vk.whole_size, 0, &mapped));
        b.items = (mapped.! as [*]T)[0..n];
        return b;
    }

    fn memory_type(self: *const Device, allowed: u32, want: u32) ?u32 {
        for i in [0..self.memory.memory_type_count) {
            if (allowed & ((1 as u32) << (i as u5)) != 0 and self.memory.memory_types[i].property_flags & want == want)
                return i as u32;
        }
        return null;
    }

    // 计算核：spv 是 .spv 的字节（#gpu_module 给的），entry 是 @kernel 的函数名
    pub fn kernel(self: *Device, spv: []const u8, entry: []const u8) !Kernel {
        if (spv.len == 0 or spv.len % 4 != 0) return error.vulkan;
        // Vulkan 要按 4 字节对齐的字：嵌进程序的字节不一定对齐，拷一份
        const words = mem.alloc(self.a, u32, spv.len / 4);
        defer mem.free(self.a, words);
        mem.copy((words.ptr as [*]u8)[0..spv.len], spv);
        var k = Kernel{ .dev = self, .module = 0, .entry = c.dupe_z(self.a, entry) };
        errdefer k.deinit();
        try check(self.f.create_shader_module(
            self.device,
            &.{ .code_size = spv.len, .code = words.ptr },
            null,
            &k.module
        ));
        return k;
    }
};

// 只留要的那几样，别的关掉（会的不一定都想开：有的开了就慢）
fn keep(on: []u32, wanted: []const u32) void {
    for *x, i in on, [0 as u32 ..) { if (!wanted.contains(i)) x.* = 0; }
}

/// 缓冲放在哪：shared 是主存里有缓存的那种，宿主和计算核读写都不慢；local 是显存，计算核来回用的（几趟之间的中间结果）快得多，
/// 宿主写进去还行、读出来很慢（没有缓存，每秒几百 MB）
@also_called("MemoryType", "Usage", "Placement")
pub const Where = enum { shared, local };

// 设备上的存储缓冲（宿主那边的；计算核的参数那边是 gpu.Buffer / gpu.RwBuffer）：items 是宿主看到的内容（映射着的显存）
pub const DeviceBuffer(T: type) = struct {
    dev: *Device,
    handle: u64,
    memory: u64,
    items: []T,

    pub fn deinit(self: *Self) void {
        const f = &self.dev.f;
        const d = self.dev.device;
        if (self.memory != 0) {
            if (self.items.len != 0) f.unmap_memory(d, self.memory);
            f.free_memory(d, self.memory, null);
        }
        if (self.handle != 0) f.destroy_buffer(d, self.handle, null);
        self.* = undefined;
    }
};

pub const Kernel = struct {
    dev: *Device,
    module: u64,
    entry: [:0]u8,
    set_layout: u64 = 0,
    layout: u64 = 0,
    pipeline: u64 = 0,
    bindings: u32 = 0, // 管线是按几个缓冲建的

    pub fn deinit(self: *Kernel) void {
        self.drop_pipeline();
        if (self.module != 0) self.dev.f.destroy_shader_module(self.dev.device, self.module, null);
        c.free_z(self.dev.a, self.entry);
        self.* = undefined;
    }

    fn drop_pipeline(self: *Kernel) void {
        const f = &self.dev.f;
        const d = self.dev.device;
        if (self.pipeline != 0) f.destroy_pipeline(d, self.pipeline, null);
        if (self.layout != 0) f.destroy_pipeline_layout(d, self.layout, null);
        if (self.set_layout != 0) f.destroy_descriptor_set_layout(d, self.set_layout, null);
        self.pipeline = 0;
        self.layout = 0;
        self.set_layout = 0;
    }

    // 管线：描述符集 0 的 n 个存储缓冲（绑定 0、1……）、这个入口
    fn build(self: *Kernel, n: u32) !void {
        self.drop_pipeline();
        const f = &self.dev.f;
        const d = self.dev.device;
        var bindings: [max_bindings]vk.DescriptorSetLayoutBinding = undefined;
        for i in [0..n) { bindings[i] = .{ .binding = i as u32 }; }
        try check(f.create_descriptor_set_layout(
            d,
            &.{ .binding_count = n, .bindings = &bindings },
            null,
            &self.set_layout
        ));
        const push = vk.PushConstantRange{ .stage_flags = vk.stage_compute, .offset = 0, .size = max_push };
        const layout_info = vk.PipelineLayoutCreateInfo{
            .set_layout_count = 1,
            .set_layouts = (&self.set_layout) as [*]const u64,
            .push_constant_range_count = 1,
            .push_constant_ranges = (&push) as [*]const vk.PushConstantRange,
        };
        try check(f.create_pipeline_layout(d, &layout_info, null, &self.layout));
        const info = vk.ComputePipelineCreateInfo{
            .stage = .{ .module = self.module, .name = self.entry.ptr },
            .layout = self.layout
        };
        try check(f.create_compute_pipelines(d, 0, 1, &info, null, &self.pipeline));
        self.bindings = n;
    }

    // 下发：args 是元组（.{ out, src, 2.0 as f32 }），缓冲（DeviceBuffer 或者它的指针）按先后绑定（描述符集 0 的绑定 0、1……），
    // 数、向量、结构体按先后排进 push constant；groups 是三个方向的工作组数；等 GPU 跑完再返回
    pub fn dispatch(self: *Kernel, args: $A, groups: [3]u32) !void {
        comptime {
            if (buffer_count(A) > max_bindings) #compile_error("a dispatch binds at most 16 buffers");
            if (push_bytes(A) > max_push)
                #compile_error("a dispatch's numbers (push constants) take at most 128 bytes");
        }
        var handles: [max_bindings]u64 = undefined;
        var n: usize = 0;
        var words: [max_push / 8]u64 = undefined; // 按 8 字节对齐的一块
        const push = (&words) as [*]u8;
        var used: usize = 0;
        for fd in #fields(A) {
            if (comptime is_buffer(fd.type)) {
                handles[n] = #field(args, fd.name).handle;
                n += 1;
            } else {
                comptime check_number(fd.type);
                used = used.next_multiple_of(#align_of(fd.type));
                const one = #field(args, fd.name);
                mem.copy(push[used .. used + #size_of(fd.type)], mem.as_bytes(&one));
                used += #size_of(fd.type);
            }
        }
        return self.submit(handles[0..n], push[0..used], groups);
    }

    fn submit(self: *Kernel, buffers: []const u64, push: []const u8, groups: [3]u32) !void {
        const n = buffers.len as u32;
        if (self.pipeline == 0 or self.bindings != n) (try self.build(n));
        const dev = self.dev;
        const f = &dev.f;
        const d = dev.device;
        try check(f.reset_descriptor_pool(d, dev.descriptors, 0));
        var set: u64 = 0;
        try check(f.allocate_descriptor_sets(
            d,
            &.{ .descriptor_pool = dev.descriptors, .set_layouts = (&self.set_layout) as [*]const u64 },
            &set
        ));
        var infos: [max_bindings]vk.DescriptorBufferInfo = undefined;
        var writes: [max_bindings]vk.WriteDescriptorSet = undefined;
        for b, i in buffers, [0..) {
            infos[i] = .{ .buffer = b };
            writes[i] = .{ .dst_set = set, .dst_binding = i as u32, .buffer_info = &infos[i] };
        }
        f.update_descriptor_sets(d, n, &writes, 0, null);
        try check(f.reset_command_buffer(dev.cmd, 0));
        try check(f.begin_command_buffer(dev.cmd, &.{}));
        f.cmd_bind_pipeline(dev.cmd, vk.pipeline_bind_point_compute, self.pipeline);
        f.cmd_bind_descriptor_sets(dev.cmd, vk.pipeline_bind_point_compute, self.layout, 0, 1, &set, 0, null);
        if (push.len != 0)
            f.cmd_push_constants(
                dev.cmd, self.layout, vk.stage_compute, 0, push.len as u32, push.ptr as *const anyopaque
            );
        f.cmd_dispatch(dev.cmd, groups[0], groups[1], groups[2]);
        try check(f.end_command_buffer(dev.cmd));
        try check(f.reset_fences(d, 1, &dev.fence));
        try check(f.queue_submit(dev.queue, 1, &.{ .command_buffers = (&dev.cmd) as [*]const vk.Handle }, dev.fence));
        try check(f.wait_for_fences(d, 1, &dev.fence, 1, 0xFFFF_FFFF_FFFF_FFFF));
    }
};

// 下发的元组里这一项是缓冲吗（DeviceBuffer 或者它的指针）：别的当 push constant 的数
fn is_buffer(T: type) bool {
    const U = if (#type_kind(T) == .pointer) #elem(T) else T;
    return #type_kind(U) == .struct_ and #has_field(U, "handle") and #has_field(U, "items");
}

// push constant：32 / 64 位的数、它们的向量、结构体（同计算核那边认的；结构体两边是同一个 @layout(.std430) 的声明）
fn check_number(T: type) void {
    const k = #type_kind(T);
    if (k == .struct_) return;
    const E = if (k == .vector) #elem(T) else T;
    const one = #type_kind(E);
    if ((one != .int and one != .float) or (#size_of(E) != 4 and #size_of(E) != 8))
        #compile_error("a dispatch takes buffers and push constants: 32- or 64-bit numbers, vectors of them, @layout(.std430) structs");
}

// 元组里有几个缓冲
fn buffer_count(A: type) usize {
    var n: usize = 0;
    for fd in #fields(A) {
        if (is_buffer(fd.type)) n += 1;
    }
    return n;
}

// 元组里的 push constant 一共几个字节（各按自己的对齐排）
fn push_bytes(A: type) usize {
    var used: usize = 0;
    for fd in #fields(A) {
        if (!is_buffer(fd.type)) used = used.next_multiple_of(#align_of(fd.type)) + #size_of(fd.type);
    }
    return used;
}
