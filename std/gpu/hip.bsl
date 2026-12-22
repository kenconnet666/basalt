//*
宿主那边：经 HIP 在 AMD 的 GPU 上跑计算核（--target=amdgcn-amdhsa 编出的 .hsaco；syntax.md 第 19.2 节、plan.md 的 AMDGPU 一行）。
写法同 Vulkan 的（host.bsl），差别：计算核的参数照原样从 kernarg 段收（缓冲是设备上的地址、数是值本身），没有 push constant；
.hsaco 里没有工作组的大小，下发时要给（kernel 的第三个参数，同计算核上 @kernel(x, y, z) 写的）。

    var dev = try gpu.HipDevice.init(a);
    var src = try dev.buffer(f32, n);
    for *x, i in src.items, [0..) { x.* = i as f32; }
    var out = try dev.buffer(f32, n);
    var k = try dev.kernel(#gpu_module("kernels.bsl", "amdgcn-amdhsa"), "scale_add", .{ 64, 1, 1 });
    try k.dispatch(.{ out, src }, .{ n / 64, 1, 1 });   // 缓冲按先后成为参数、数也按先后；下发前把宿主那份拷上去、等完拷回来
    // out.items 里就是结果

- 设备：HIP 运行时（Windows 的 amdhip64_7.dll（驱动带的，不用装 SDK）、Linux 的 libamdhip64.so；载不到是 error.no_hip，没有 AMD 的 GPU 是 error.no_gpu）。
- 缓冲：优先用统一内存（hipMallocManaged：宿主和设备看到同一份，items 直接指着它，下发不拷、等完成就读得到）；
  驱动不给的话（载不到这个函数或者分配失败）退回设备上的内存（hipMalloc）加宿主那份 items，下发时整份拷上去、跑完整份拷回来。
- 事件和多流（2026-12-20）：`dev.new_event()`（`record()` 排进默认流、`wait()` 等它发生、`elapsed_ms(start)` 两个事件之间的毫秒数——计时）、`dev.new_stream()`（`k.dispatch_on(&stream, args, groups)` 往指定的流里排、`stream.wait()`；`stream.wait_for(&event)` 让流等别的流里的事件）。
- 下发：dispatch 等下发完成（hipDeviceSynchronize）；dispatch_async 只排进设备的流就返回（缓冲得是统一内存），之后 Device.wait() 等流里的都完成——
  这样宿主能在 GPU 算的时候做别的、几次下发也按先后在流里排着。
*//

import builtin;
import std.core.mem;
import std.core.c;
import std.sys;

const memcpy_host_to_device: i32 = 1;
const memcpy_device_to_host: i32 = 2;
// 一次下发最多几个参数
const max_args: usize = 32;

fn check(r: i32) !void {
    if (r != 0) return error.hip;
}

// HIP 运行时里用到的函数（运行时载，同 vulkan.bsl 的写法）
const Fns = struct {
    init: *fn (u32) i32,
    set_device: *fn (i32) i32,
    device_count: *fn (*i32) i32,
    malloc: *fn (*?*anyopaque, usize) i32,
    malloc_managed: ?*fn (*?*anyopaque, usize, u32) i32, // 统一内存（可能没有）
    free: *fn (?*anyopaque) i32,
    memcpy: *fn (?*anyopaque, ?*const anyopaque, usize, i32) i32,
    module_load_data: *fn (*?*anyopaque, *const anyopaque) i32,
    module_unload: *fn (?*anyopaque) i32,
    module_get_function: *fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) i32,
    launch: *fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, ?[*]?*anyopaque, ?[*]?*anyopaque) i32,
    synchronize: *fn () i32,
    stream_create: *fn (*?*anyopaque) i32,
    stream_sync: *fn (?*anyopaque) i32,
    stream_destroy: *fn (?*anyopaque) i32,
    event_create: *fn (*?*anyopaque) i32,
    event_record: *fn (?*anyopaque, ?*anyopaque) i32,
    event_sync: *fn (?*anyopaque) i32,
    event_elapsed: *fn (*f32, ?*anyopaque, ?*anyopaque) i32,
    event_destroy: *fn (?*anyopaque) i32,
    stream_wait_event: *fn (?*anyopaque, ?*anyopaque, u32) i32,
};

pub const Device = struct {
    a: mem.Allocator,
    lib: sys.Library,
    f: Fns,
    stream: ?*anyopaque = null, // dispatch_async 排队的流

    pub fn init(a: mem.Allocator) !Device {
        const name = if (builtin.os == .windows) "amdhip64_7.dll" else "libamdhip64.so";
        var lib = sys.Library.open(name) catch return error.no_hip;
        errdefer lib.deinit();
        const f = Fns{
            .init = try lib.require(*fn (u32) i32, "hipInit"),
            .set_device = try lib.require(*fn (i32) i32, "hipSetDevice"),
            .device_count = try lib.require(*fn (*i32) i32, "hipGetDeviceCount"),
            .malloc = try lib.require(*fn (*?*anyopaque, usize) i32, "hipMalloc"),
            .malloc_managed = lib.symbol(*fn (*?*anyopaque, usize, u32) i32, "hipMallocManaged"),
            .free = try lib.require(*fn (?*anyopaque) i32, "hipFree"),
            .memcpy = try lib.require(*fn (?*anyopaque, ?*const anyopaque, usize, i32) i32, "hipMemcpy"),
            .module_load_data = try lib.require(*fn (*?*anyopaque, *const anyopaque) i32, "hipModuleLoadData"),
            .module_unload = try lib.require(*fn (?*anyopaque) i32, "hipModuleUnload"),
            .module_get_function = try lib.require(
                *fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) i32, "hipModuleGetFunction"
            ),
            .launch = try lib.require(
                *fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, ?[*]?*anyopaque, ?[*]?*anyopaque) i32,
                "hipModuleLaunchKernel"
            ),
            .synchronize = try lib.require(*fn () i32, "hipDeviceSynchronize"),
            .stream_create = try lib.require(*fn (*?*anyopaque) i32, "hipStreamCreate"),
            .stream_sync = try lib.require(*fn (?*anyopaque) i32, "hipStreamSynchronize"),
            .stream_destroy = try lib.require(*fn (?*anyopaque) i32, "hipStreamDestroy"),
            .event_create = try lib.require(*fn (*?*anyopaque) i32, "hipEventCreate"),
            .event_record = try lib.require(*fn (?*anyopaque, ?*anyopaque) i32, "hipEventRecord"),
            .event_sync = try lib.require(*fn (?*anyopaque) i32, "hipEventSynchronize"),
            .event_elapsed = try lib.require(*fn (*f32, ?*anyopaque, ?*anyopaque) i32, "hipEventElapsedTime"),
            .event_destroy = try lib.require(*fn (?*anyopaque) i32, "hipEventDestroy"),
            .stream_wait_event = try lib.require(*fn (?*anyopaque, ?*anyopaque, u32) i32, "hipStreamWaitEvent"),
        };
        if (f.init(0) != 0) return error.no_gpu;
        var count: i32 = 0;
        if (f.device_count(&count) != 0 or count == 0) return error.no_gpu;
        try check(f.set_device(0));
        var stream: ?*anyopaque = null;
        try check(f.stream_create(&stream));
        return .{ .a, .lib, .f, .stream };
    }

    // 等流里排着的下发都完成（dispatch_async 之后、读统一内存的缓冲之前）
    pub fn wait(self: *Device) !void {
        try check(self.f.stream_sync(self.stream));
    }

    /// 另开一条流（多流：不同流里的下发可以同时在设备上跑，流内按先后）
    pub fn new_stream(self: *Device) !Stream {
        var h: ?*anyopaque = null;
        try check(self.f.stream_create(&h));
        return .{ .dev = self, .handle = h };
    }

    /// 事件（计时、流之间排先后）
    pub fn new_event(self: *Device) !Event {
        var h: ?*anyopaque = null;
        try check(self.f.event_create(&h));
        return .{ .dev = self, .handle = h };
    }

    pub fn deinit(self: *Device) void {
        if (self.stream != null) _ = self.f.stream_destroy(self.stream);
        self.lib.deinit();
        self.* = undefined;
    }

    // n 个 T 的缓冲：设备上的内存加宿主那份（items，内容没初始化）
    pub fn buffer(self: *Device, T: type, n: usize) !DeviceBuffer(T) {
        const bytes = #max(n * #size_of(T), 4);
        var b = DeviceBuffer(T){ .dev = self, .ptr = null, .items = &.{} };
        errdefer b.deinit();
        if (self.f.malloc_managed) |mm| { // 统一内存（hipMemAttachGlobal）：items 直接指着它
            if (mm(&b.ptr, bytes, 1) == 0) {
                b.managed = true;
                b.items = (b.ptr.! as [*]T)[0..n];
                return b;
            }
            b.ptr = null;
        }
        try check(self.f.malloc(&b.ptr, bytes));
        b.items = mem.alloc(self.a, T, n);
        return b;
    }

    // 计算核：image 是 .hsaco 的字节（#gpu_module(…, "amdgcn-amdhsa") 给的），entry 是 @kernel 的函数名，
    // local 是工作组的大小（同计算核上 @kernel(x, y, z) 写的）
    pub fn kernel(self: *Device, image: []const u8, entry: []const u8, local: [3]u32) !Kernel {
        if (image.len == 0) return error.hip;
        var k = Kernel{ .dev = self, .module = null, .func = null, .local = local };
        errdefer k.deinit();
        try check(self.f.module_load_data(&k.module, image.ptr as *const anyopaque));
        const name = c.dupe_z(self.a, entry);
        defer mem.free(self.a, name);
        try check(self.f.module_get_function(&k.func, k.module, name.ptr));
        return k;
    }
};

// 设备上的缓冲：ptr 是设备地址（计算核收到的），items 是宿主那份（下发时拷上去、跑完拷回来）
pub const DeviceBuffer(T: type) = struct {
    dev: *Device,
    ptr: ?*anyopaque,
    items: []T,
    managed: bool = false, // 统一内存：items 就是设备能读写的那份，不用拷

    pub fn deinit(self: *Self) void {
        if (self.items.len != 0 and !self.managed) mem.free(self.dev.a, self.items);
        if (self.ptr != null) _ = self.dev.f.free(self.ptr);
        self.* = undefined;
    }

    fn upload(self: *Self) !void {
        if (self.items.len == 0 or self.managed) return;
        try check(self.dev.f.memcpy(
            self.ptr, self.items.ptr as *const anyopaque, self.items.len * #size_of(T), memcpy_host_to_device
        ));
    }

    fn download(self: *Self) !void {
        if (self.items.len == 0 or self.managed) return;
        try check(self.dev.f.memcpy(
            self.items.ptr as *anyopaque, self.ptr, self.items.len * #size_of(T), memcpy_device_to_host
        ));
    }
};

/// 一条流：dispatch_on 往里排下发，wait 等它里面的都完成
pub const Stream = struct {
    dev: *Device,
    handle: ?*anyopaque,

    pub fn wait(self: *Stream) !void {
        try check(self.dev.f.stream_sync(self.handle));
    }

    /// 这条流里后面排的，要等事件（在别的流里 record 的）发生了才开始
    pub fn wait_for(self: *Stream, e: *Event) !void {
        try check(self.dev.f.stream_wait_event(self.handle, e.handle, 0));
    }

    pub fn deinit(self: *Stream) void {
        if (self.handle != null) _ = self.dev.f.stream_destroy(self.handle);
        self.handle = null;
    }
};

/// 事件：record 排进流里，流走到这里时发生；两个事件之间的毫秒数用 elapsed_ms
pub const Event = struct {
    dev: *Device,
    handle: ?*anyopaque,

    /// 在设备的默认流（dispatch_async 用的）里排一个
    pub fn record(self: *Event) !void {
        try check(self.dev.f.event_record(self.handle, self.dev.stream));
    }

    pub fn record_on(self: *Event, s: *Stream) !void {
        try check(self.dev.f.event_record(self.handle, s.handle));
    }

    /// 等它发生
    pub fn wait(self: *Event) !void {
        try check(self.dev.f.event_sync(self.handle));
    }

    /// 从 start 到这个事件的毫秒数（两个都要已经发生；先 wait）
    pub fn elapsed_ms(self: *Event, start: *Event) !f32 {
        var ms: f32 = 0;
        try check(self.dev.f.event_elapsed(&ms, start.handle, self.handle));
        return ms;
    }

    pub fn deinit(self: *Event) void {
        if (self.handle != null) _ = self.dev.f.event_destroy(self.handle);
        self.handle = null;
    }
};

pub const Kernel = struct {
    dev: *Device,
    module: ?*anyopaque,
    func: ?*anyopaque,
    local: [3]u32,

    pub fn deinit(self: *Kernel) void {
        if (self.module != null) _ = self.dev.f.module_unload(self.module);
        self.* = undefined;
    }

    // 下发：args 是元组（.{ out, src, 2.0 as f32 }），缓冲（DeviceBuffer 或者它的指针）和数按先后成为计算核的参数；
    // groups 是三个方向的工作组数；缓冲整份拷上去、跑完等完整份拷回来
    pub fn dispatch(self: *Kernel, args: $A, groups: [3]u32) !void {
        try self.run(args, groups, false);
    }

    // 异步下发：排进设备的流就返回（缓冲都得是统一内存：不然没法在 GPU 算的时候读写宿主那份，error.hip_not_managed）；
    // 之后 Device.wait() 等完成。几次下发按先后在流里排着，后一次看得到前一次的结果
    pub fn dispatch_async(self: *Kernel, args: $A, groups: [3]u32) !void {
        try self.run(args, groups, true);
    }

    /// 排进指定的流（Device.new_stream）就返回；缓冲得是统一内存；之后 Stream.wait()
    pub fn dispatch_on(self: *Kernel, s: *Stream, args: $A, groups: [3]u32) !void {
        try self.run_on(args, groups, true, s.handle);
    }

    fn run(self: *Kernel, args: $A, groups: [3]u32, async_: bool) !void {
        try self.run_on(args, groups, async_, self.dev.stream);
    }

    fn run_on(self: *Kernel, args: $A, groups: [3]u32, async_: bool, stream: ?*anyopaque) !void {
        comptime {
            if (#fields(A).len > max_args) #compile_error("a dispatch takes at most 32 arguments");
        }
        var params: [max_args]?*anyopaque = undefined;
        var n: usize = 0;
        var local_args = args;
        for fd in #fields(A) {
            if (comptime is_buffer(fd.type)) {
                const b = buffer_ptr(&#field(local_args, fd.name));
                if (async_ and !b.managed) return error.hip_not_managed;
                try b.upload();
                params[n] = (&b.ptr) as *anyopaque;
            } else {
                comptime check_number(fd.type);
                params[n] = (&#field(local_args, fd.name)) as *anyopaque;
            }
            n += 1;
        }
        const f = &self.dev.f;
        try check(f.launch(
            self.func, groups[0], groups[1], groups[2], self.local[0], self.local[1], self.local[2], 0,
            if (async_) stream else null, &params, null
        ));
        if (async_) return; // 参数在下发时已经拷进命令里：params 这个栈数组可以放掉
        try check(f.synchronize());
        for fd in #fields(A) {
            if (comptime is_buffer(fd.type)) try buffer_ptr(&#field(local_args, fd.name)).download();
        }
    }
};

// DeviceBuffer 或者它的指针：给出指向缓冲的指针
fn buffer_ptr(x: $P) P {
    return x;
}

fn is_buffer(T: type) bool {
    const U = if (#type_kind(T) == .pointer) #elem(T) else T;
    return #type_kind(U) == .struct_ and #has_field(U, "ptr") and #has_field(U, "items");
}

fn check_number(T: type) void {
    const k = #type_kind(T);
    if ((k != .int and k != .float) or (#size_of(T) != 4 and #size_of(T) != 8))
        #compile_error("a dispatch takes buffers and 32- or 64-bit numbers");
}
