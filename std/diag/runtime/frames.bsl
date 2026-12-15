import builtin;

// Windows 由系统抓返回地址。其他目标直接使用平台展开器，采集阶段不初始化符号库。
// C ABI 的转接层与 .impl 都禁止内联和相互尾调，跳过这两帧后才是调用者。
@inline(.never)
export fn bs_capture_stack(pcs: [*]usize, max: u32, skip: u32) u32 {
    if (max == 0 or skip > 0xfffffffd) return 0;
    if (builtin.os == .windows) {
        return RtlCaptureStackBackTrace(skip + 2, max, pcs, null) as u32;
    } else {
        var trace = Capture{ .pcs, .max, .skip = skip + 2 };
        _ = _Unwind_Backtrace(collect, &trace);
        return trace.count;
    }
}

const Capture = struct {
    pcs: [*]usize,
    max: u32,
    skip: u32,
    count: u32 = 0,
};

const end_of_stack: i32 = 5; // _URC_END_OF_STACK

fn collect(ctx: *anyopaque, trace: *Capture) i32 {
    if (trace.skip != 0) {
        trace.skip -= 1;
        return 0;
    }
    if (trace.count >= trace.max) return end_of_stack;
    var pc: usize = 0;
    if (builtin.arch == "armv7") {
        // ARM EHABI 的 _Unwind_GetIP 是内联函数，取核心寄存器 r15 并去掉 Thumb 模式位。
        if (_Unwind_VRS_Get(ctx, 0, 15, 0, &pc) != 0) return end_of_stack;
        pc &= ~(1 as usize);
    } else {
        var before: i32 = 0;
        pc = _Unwind_GetIPInfo(ctx, &before);
        // 信号帧有时直接给出出错的指令。统一按返回地址存储，符号化时减一。
        if (before != 0) pc +%= 1;
    }
    if (pc == 0) return end_of_stack;
    trace.pcs[trace.count] = pc;
    trace.count += 1;
    return if (trace.count == trace.max) end_of_stack else 0;
}

extern fn RtlCaptureStackBackTrace(skip: u32, max: u32, pcs: [*]usize, hash: ?*u32) u16;
extern fn _Unwind_Backtrace(callback: *fn (*anyopaque, *Capture) i32, trace: *Capture) i32;
extern fn _Unwind_GetIPInfo(ctx: *anyopaque, before: *i32) usize;
extern fn _Unwind_VRS_Get(ctx: *anyopaque, group: i32, reg: u32, rep: i32, value: *usize) i32;

// 运行时共用的符号化结果。与 basalt_rt.h 的 BsFrameInfo 对齐，不引入堆和格式化模块。
pub const FrameInfo = struct {
    func: [256]u8,
    file: [512]u8,
    line: i32,

    pub fn resolve(self: *FrameInfo, pc: usize) void {
        if (#offset_of(FrameInfo, "file") != 256 or #offset_of(FrameInfo, "line") != 768 or #size_of(FrameInfo) != 772) {
            #compile_error("FrameInfo must match BsFrameInfo in basalt_rt.h");
        }
        bs_symbolize(#ptr_from_int(*const anyopaque, pc), self);
    }

    pub fn function(self: *const FrameInfo) []const u8 {
        return terminated(&self.func);
    }

    pub fn path(self: *const FrameInfo) []const u8 {
        return terminated(&self.file);
    }
};

fn terminated(bytes: []const u8) []const u8 {
    for (bytes, 0..) |c, i| {
        if (c == 0) return bytes[0..i];
    }
    return bytes;
}

extern fn bs_symbolize(pc: *const anyopaque, out: *FrameInfo) void;
