//*
Vulkan 1.3 计算用到的那部分（照 Khronos 的 vulkan_core.h 手写：结构体的字段、编号一个个对过；syntax.md 第 19.2 节）。
不链 Vulkan：运行时经 sys.Library 载加载器（Windows 的 vulkan-1.dll、Linux 的 libvulkan.so.1），函数按名字取——加载器把 1.0 的
核心函数都导出了。句柄：实例、物理设备、设备、队列、命令缓冲是指针，别的是 u64（同头文件在 64 位上的写法）。
宿主那边的封装在 host.bsl；这里只是绑定，不做别的。
*//

import std.sys;

pub const Result = i32; // VkResult：0 是成功，负的是错误

pub const success: Result = 0;
pub const incomplete: Result = 5; // 给的数组装不下全部（列设备时：只用前面的）
pub const error_initialization_failed: Result = -3;
pub const error_incompatible_driver: Result = -9; // 有加载器、没有能用的驱动（没有显卡的机器）
pub const api_version_1_3: u32 = (1 << 22) | (3 << 12);
pub const whole_size: u64 = 0xFFFF_FFFF_FFFF_FFFF;

// VkStructureType 里用到的
pub const StructureType = enum(u32) {
    application_info = 0,
    instance_create_info = 1,
    device_queue_create_info = 2,
    device_create_info = 3,
    submit_info = 4,
    memory_allocate_info = 5,
    fence_create_info = 8,
    buffer_create_info = 12,
    shader_module_create_info = 16,
    pipeline_shader_stage_create_info = 18,
    compute_pipeline_create_info = 29,
    pipeline_layout_create_info = 30,
    descriptor_set_layout_create_info = 32,
    descriptor_pool_create_info = 33,
    descriptor_set_allocate_info = 34,
    write_descriptor_set = 35,
    command_pool_create_info = 39,
    command_buffer_allocate_info = 40,
    command_buffer_begin_info = 42,
    vulkan_11_features = 49,
    vulkan_12_features = 51,
    physical_device_features_2 = 1000059000,
};

pub const api_version_1_2: u32 = (1 << 22) | (2 << 12);

// 显卡会什么：每样一个 VkBool32，按头文件里的次序（VkPhysicalDeviceFeatures2 / Vulkan11Features / Vulkan12Features）。
// 只有计算核里的数用得着的几样有名字
pub const Features = struct {
    s_type: StructureType = .physical_device_features_2,
    next: ?*anyopaque = null,
    on: [55]u32 = #splat([55]u32, 0),

    pub const numbers = [_]u32{ 39, 40, 41 }; // shaderFloat64、shaderInt64、shaderInt16
};

pub const Features11 = struct {
    s_type: StructureType = .vulkan_11_features,
    next: ?*anyopaque = null,
    on: [12]u32 = #splat([12]u32, 0),

    pub const numbers = [_]u32{ 0, 1, 2 }; // 缓冲、uniform、push constant 里放 16 位的
};

pub const Features12 = struct {
    s_type: StructureType = .vulkan_12_features,
    next: ?*anyopaque = null,
    on: [47]u32 = #splat([47]u32, 0),

    // 缓冲、uniform、push constant 里放 8 位的，64 位的原子操作，shaderFloat16、shaderInt8，@layout(.scalar)、uniform 里的 std430
    pub const numbers = [_]u32{ 2, 3, 4, 5, 6, 7, 8, 31, 33 };
};

pub const descriptor_type_storage_buffer: u32 = 7;
pub const pipeline_bind_point_compute: u32 = 1;
pub const memory_host_visible: u32 = 0x2;
pub const memory_host_coherent: u32 = 0x4;
pub const memory_host_cached: u32 = 0x8;
pub const memory_device_local: u32 = 0x1;
pub const queue_compute: u32 = 0x2;
pub const stage_compute: u32 = 0x20;
pub const buffer_usage_storage: u32 = 0x20;
pub const command_pool_reset_buffer: u32 = 0x2;
pub const command_buffer_one_time: u32 = 0x1;

pub const Handle = ?*anyopaque; // VkInstance、VkPhysicalDevice、VkDevice、VkQueue、VkCommandBuffer

pub const ApplicationInfo = struct {
    s_type: StructureType = .application_info,
    next: ?*const anyopaque = null,
    application_name: ?[*:0]const u8 = null,
    application_version: u32 = 0,
    engine_name: ?[*:0]const u8 = null,
    engine_version: u32 = 0,
    api_version: u32 = api_version_1_3,
};

pub const InstanceCreateInfo = struct {
    s_type: StructureType = .instance_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    application_info: ?*const ApplicationInfo = null,
    enabled_layer_count: u32 = 0,
    enabled_layer_names: ?[*]const [*:0]const u8 = null,
    enabled_extension_count: u32 = 0,
    enabled_extension_names: ?[*]const [*:0]const u8 = null,
};

pub const Extent3D = struct { width: u32, height: u32, depth: u32 };

pub const QueueFamilyProperties = struct {
    queue_flags: u32 = 0,
    queue_count: u32 = 0,
    timestamp_valid_bits: u32 = 0,
    min_image_transfer_granularity: Extent3D = .{ .width = 0, .height = 0, .depth = 0 },
};

pub const DeviceQueueCreateInfo = struct {
    s_type: StructureType = .device_queue_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    queue_family_index: u32,
    queue_count: u32 = 1,
    queue_priorities: ?[*]const f32,
};

pub const DeviceCreateInfo = struct {
    s_type: StructureType = .device_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    queue_create_info_count: u32 = 1,
    queue_create_infos: ?[*]const DeviceQueueCreateInfo,
    enabled_layer_count: u32 = 0,
    enabled_layer_names: ?[*]const [*:0]const u8 = null,
    enabled_extension_count: u32 = 0,
    enabled_extension_names: ?[*]const [*:0]const u8 = null,
    enabled_features: ?*const anyopaque = null, // 走 next 里的 Features 时要是 null
};

// VkPhysicalDeviceProperties：只看开头的版本，后面的限制（824 字节里剩下的）不拆开
pub const PhysicalDeviceProperties = struct {
    api_version: u32,
    rest: [255]u32,
};

pub const BufferCreateInfo = struct {
    s_type: StructureType = .buffer_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    size: u64,
    usage: u32,
    sharing_mode: u32 = 0, // VK_SHARING_MODE_EXCLUSIVE
    queue_family_index_count: u32 = 0,
    queue_family_indices: ?[*]const u32 = null,
};

pub const MemoryRequirements = struct { size: u64 = 0, alignment: u64 = 0, memory_type_bits: u32 = 0 };

pub const MemoryType = struct { property_flags: u32, heap_index: u32 };
pub const MemoryHeap = struct { size: u64, flags: u32 };

pub const PhysicalDeviceMemoryProperties = struct {
    memory_type_count: u32,
    memory_types: [32]MemoryType,
    memory_heap_count: u32,
    memory_heaps: [16]MemoryHeap,
};

pub const MemoryAllocateInfo = struct {
    s_type: StructureType = .memory_allocate_info,
    next: ?*const anyopaque = null,
    allocation_size: u64,
    memory_type_index: u32,
};

pub const ShaderModuleCreateInfo = struct {
    s_type: StructureType = .shader_module_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    code_size: usize, // 字节数（4 的倍数）
    code: [*]const u32,
};

pub const DescriptorSetLayoutBinding = struct {
    binding: u32,
    descriptor_type: u32 = descriptor_type_storage_buffer,
    descriptor_count: u32 = 1,
    stage_flags: u32 = stage_compute,
    immutable_samplers: ?*const anyopaque = null,
};

pub const DescriptorSetLayoutCreateInfo = struct {
    s_type: StructureType = .descriptor_set_layout_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    binding_count: u32,
    bindings: ?[*]const DescriptorSetLayoutBinding,
};

pub const PushConstantRange = struct { stage_flags: u32, offset: u32, size: u32 };

pub const PipelineLayoutCreateInfo = struct {
    s_type: StructureType = .pipeline_layout_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    set_layout_count: u32,
    set_layouts: ?[*]const u64,
    push_constant_range_count: u32 = 0,
    push_constant_ranges: ?[*]const PushConstantRange = null,
};

pub const PipelineShaderStageCreateInfo = struct {
    s_type: StructureType = .pipeline_shader_stage_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    stage: u32 = stage_compute,
    module: u64,
    name: [*:0]const u8,
    specialization_info: ?*const anyopaque = null,
};

pub const ComputePipelineCreateInfo = struct {
    s_type: StructureType = .compute_pipeline_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    stage: PipelineShaderStageCreateInfo,
    layout: u64,
    base_pipeline_handle: u64 = 0,
    base_pipeline_index: i32 = -1,
};

pub const DescriptorPoolSize = struct { kind: u32 = descriptor_type_storage_buffer, descriptor_count: u32 };

pub const DescriptorPoolCreateInfo = struct {
    s_type: StructureType = .descriptor_pool_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    max_sets: u32,
    pool_size_count: u32 = 1,
    pool_sizes: ?[*]const DescriptorPoolSize,
};

pub const DescriptorSetAllocateInfo = struct {
    s_type: StructureType = .descriptor_set_allocate_info,
    next: ?*const anyopaque = null,
    descriptor_pool: u64,
    descriptor_set_count: u32 = 1,
    set_layouts: ?[*]const u64,
};

pub const DescriptorBufferInfo = struct { buffer: u64, offset: u64 = 0, range: u64 = whole_size };

pub const WriteDescriptorSet = struct {
    s_type: StructureType = .write_descriptor_set,
    next: ?*const anyopaque = null,
    dst_set: u64,
    dst_binding: u32,
    dst_array_element: u32 = 0,
    descriptor_count: u32 = 1,
    descriptor_type: u32 = descriptor_type_storage_buffer,
    image_info: ?*const anyopaque = null,
    buffer_info: ?*const DescriptorBufferInfo,
    texel_buffer_view: ?*const anyopaque = null,
};

pub const CommandPoolCreateInfo = struct {
    s_type: StructureType = .command_pool_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = command_pool_reset_buffer,
    queue_family_index: u32,
};

pub const CommandBufferAllocateInfo = struct {
    s_type: StructureType = .command_buffer_allocate_info,
    next: ?*const anyopaque = null,
    command_pool: u64,
    level: u32 = 0, // VK_COMMAND_BUFFER_LEVEL_PRIMARY
    command_buffer_count: u32 = 1,
};

pub const CommandBufferBeginInfo = struct {
    s_type: StructureType = .command_buffer_begin_info,
    next: ?*const anyopaque = null,
    flags: u32 = command_buffer_one_time,
    inheritance_info: ?*const anyopaque = null,
};

pub const SubmitInfo = struct {
    s_type: StructureType = .submit_info,
    next: ?*const anyopaque = null,
    wait_semaphore_count: u32 = 0,
    wait_semaphores: ?*const anyopaque = null,
    wait_dst_stage_mask: ?*const u32 = null,
    command_buffer_count: u32 = 1,
    command_buffers: ?[*]const Handle,
    signal_semaphore_count: u32 = 0,
    signal_semaphores: ?*const anyopaque = null,
};

pub const FenceCreateInfo = struct {
    s_type: StructureType = .fence_create_info,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
};

// 用到的函数：载加载器时一个个按名字取（Fns.load）。都是 C 的调用约定（VKAPI_CALL 在 64 位上就是 C 的）
pub const Fns = struct {
    create_instance: *fn (*const InstanceCreateInfo, ?*const anyopaque, *Handle) Result,
    destroy_instance: *fn (Handle, ?*const anyopaque) void,
    enumerate_physical_devices: *fn (Handle, *u32, ?[*]Handle) Result,
    get_physical_device_queue_family_properties: *fn (Handle, *u32, ?[*]QueueFamilyProperties) void,
    get_physical_device_memory_properties: *fn (Handle, *PhysicalDeviceMemoryProperties) void,
    get_physical_device_properties: *fn (Handle, *PhysicalDeviceProperties) void,
    get_physical_device_features2: *fn (Handle, *Features) void,
    create_device: *fn (Handle, *const DeviceCreateInfo, ?*const anyopaque, *Handle) Result,
    destroy_device: *fn (Handle, ?*const anyopaque) void,
    get_device_queue: *fn (Handle, u32, u32, *Handle) void,
    create_buffer: *fn (Handle, *const BufferCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_buffer: *fn (Handle, u64, ?*const anyopaque) void,
    get_buffer_memory_requirements: *fn (Handle, u64, *MemoryRequirements) void,
    allocate_memory: *fn (Handle, *const MemoryAllocateInfo, ?*const anyopaque, *u64) Result,
    free_memory: *fn (Handle, u64, ?*const anyopaque) void,
    bind_buffer_memory: *fn (Handle, u64, u64, u64) Result,
    map_memory: *fn (Handle, u64, u64, u64, u32, *?*anyopaque) Result,
    unmap_memory: *fn (Handle, u64) void,
    create_shader_module: *fn (Handle, *const ShaderModuleCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_shader_module: *fn (Handle, u64, ?*const anyopaque) void,
    create_descriptor_set_layout: *fn (Handle, *const DescriptorSetLayoutCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_descriptor_set_layout: *fn (Handle, u64, ?*const anyopaque) void,
    create_pipeline_layout: *fn (Handle, *const PipelineLayoutCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_pipeline_layout: *fn (Handle, u64, ?*const anyopaque) void,
    create_compute_pipelines: *fn (Handle, u64, u32, *const ComputePipelineCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_pipeline: *fn (Handle, u64, ?*const anyopaque) void,
    create_descriptor_pool: *fn (Handle, *const DescriptorPoolCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_descriptor_pool: *fn (Handle, u64, ?*const anyopaque) void,
    reset_descriptor_pool: *fn (Handle, u64, u32) Result,
    allocate_descriptor_sets: *fn (Handle, *const DescriptorSetAllocateInfo, *u64) Result,
    update_descriptor_sets: *fn (Handle, u32, ?[*]const WriteDescriptorSet, u32, ?*const anyopaque) void,
    create_command_pool: *fn (Handle, *const CommandPoolCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_command_pool: *fn (Handle, u64, ?*const anyopaque) void,
    allocate_command_buffers: *fn (Handle, *const CommandBufferAllocateInfo, *Handle) Result,
    reset_command_buffer: *fn (Handle, u32) Result,
    begin_command_buffer: *fn (Handle, *const CommandBufferBeginInfo) Result,
    end_command_buffer: *fn (Handle) Result,
    cmd_bind_pipeline: *fn (Handle, u32, u64) void,
    cmd_bind_descriptor_sets: *fn (Handle, u32, u64, u32, u32, *const u64, u32, ?*const u32) void,
    cmd_push_constants: *fn (Handle, u64, u32, u32, u32, *const anyopaque) void,
    cmd_dispatch: *fn (Handle, u32, u32, u32) void,
    queue_submit: *fn (Handle, u32, *const SubmitInfo, u64) Result,
    create_fence: *fn (Handle, *const FenceCreateInfo, ?*const anyopaque, *u64) Result,
    destroy_fence: *fn (Handle, u64, ?*const anyopaque) void,
    reset_fences: *fn (Handle, u32, *const u64) Result,
    wait_for_fences: *fn (Handle, u32, *const u64, u32, u64) Result,

    // 一个个按 Vulkan 的名字取（名字表 names 和字段一一对应）；缺了哪个是 null
    pub fn load(lib: *const sys.Library) ?Fns {
        var f: Fns = undefined;
        for fd, i in #fields(Fns), [0..) {
            const found_name = lib.symbol(fd.type, names[i]);
            if (found_name == null) return null;
            #field(f, fd.name) = found_name;
        }
        return f;
    }
};

// Fns 的字段（按次序）在 Vulkan 里的名字
const names = [_][:0]const u8{
    "vkCreateInstance",
    "vkDestroyInstance",
    "vkEnumeratePhysicalDevices",
    "vkGetPhysicalDeviceQueueFamilyProperties",
    "vkGetPhysicalDeviceMemoryProperties",
    "vkGetPhysicalDeviceProperties",
    "vkGetPhysicalDeviceFeatures2",
    "vkCreateDevice",
    "vkDestroyDevice",
    "vkGetDeviceQueue",
    "vkCreateBuffer",
    "vkDestroyBuffer",
    "vkGetBufferMemoryRequirements",
    "vkAllocateMemory",
    "vkFreeMemory",
    "vkBindBufferMemory",
    "vkMapMemory",
    "vkUnmapMemory",
    "vkCreateShaderModule",
    "vkDestroyShaderModule",
    "vkCreateDescriptorSetLayout",
    "vkDestroyDescriptorSetLayout",
    "vkCreatePipelineLayout",
    "vkDestroyPipelineLayout",
    "vkCreateComputePipelines",
    "vkDestroyPipeline",
    "vkCreateDescriptorPool",
    "vkDestroyDescriptorPool",
    "vkResetDescriptorPool",
    "vkAllocateDescriptorSets",
    "vkUpdateDescriptorSets",
    "vkCreateCommandPool",
    "vkDestroyCommandPool",
    "vkAllocateCommandBuffers",
    "vkResetCommandBuffer",
    "vkBeginCommandBuffer",
    "vkEndCommandBuffer",
    "vkCmdBindPipeline",
    "vkCmdBindDescriptorSets",
    "vkCmdPushConstants",
    "vkCmdDispatch",
    "vkQueueSubmit",
    "vkCreateFence",
    "vkDestroyFence",
    "vkResetFences",
    "vkWaitForFences",
};
