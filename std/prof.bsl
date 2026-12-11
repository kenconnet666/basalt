//! 性能分析（std.md 的 std.prof）：区段、帧、数值曲线、消息、线程名、内存，接 Tracy（v0.15 的客户端放在
//! runtime/third_party/tracy，basalt build / run / test --profile 才编进去、开 TRACY_ENABLE，用 Tracy 的界面连上看）。
//! 不开 --profile 时这些都是空的：只走 builtin.profile 为真的那支，编译期就去掉，也不链 Tracy。
//!
//!     scope z = prof.zone(#src(), "update");   // 区段：块结束时关（scope 变量的 deinit）
//!     prof.frame();                            // 一帧结束
//!     prof.plot("fps", fps);                   // 数值曲线
//!
//! std 自己报过去的：线程名（thread.spawn 的 .name）、mem.Gpa 的分配和释放
import builtin;

const ZoneCtx = struct { id: u32, active: i32 };

/// 一个区段：zone 开、deinit 关（写成 scope 变量，块结束时自己关）
pub const Zone = struct {
    ctx: ZoneCtx,

    pub fn deinit(self: *Zone) void {
        if (builtin.profile) ___tracy_emit_zone_end(self.ctx);
    }
};

/// 开一个区段：src 写 #src()（文件、行、函数名记进 Tracy），name 是界面上显示的名字（空的显示函数名）
pub fn zone(src: builtin.Src, name: []const u8) Zone {
    if (builtin.profile) {
        const loc = ___tracy_alloc_srcloc_name(src.line, src.file.ptr, src.file.len, src.func.ptr, src.func.len, name.ptr, name.len, 0);
        return .{ .ctx = ___tracy_emit_zone_begin_alloc(loc, 1) };
    }
    return .{ .ctx = .{ .id = 0, .active = 0 } };
}

/// 一帧结束（Tracy 按帧切时间线）
pub fn frame() void {
    if (builtin.profile) ___tracy_emit_frame_mark(null);
}

/// 数值曲线的一个点：name 要一直活着（写字符串字面量）
pub fn plot(name: [*:0]const u8, value: f64) void {
    if (builtin.profile) ___tracy_emit_plot(name, value);
}

/// 时间线上的一条消息
pub fn message(text: []const u8) void {
    if (builtin.profile) ___tracy_emit_logString(2, 0, 0, text.len, text.ptr); // 2：TracyMessageSeverityInfo
}

/// 给当前线程在 Tracy 里起名（thread.spawn 的 .name 自己报；主线程要自己调）；最多 63 字节
pub fn thread_name(name: []const u8) void {
    if (builtin.profile) {
        var buf: [64]u8 = undefined;
        const n = #min(name.len, 63);
        for (0..n) |i| buf[i] = name[i];
        buf[n] = 0;
        ___tracy_set_thread_name(&buf); // Tracy 拷一份
    }
}

/// 分配器报过去的：p 起 size 字节分配了 / 放掉了（mem.Gpa 自己报；自己写的分配器也可以调）
pub fn alloc(p: [*]u8, size: usize) void {
    if (builtin.profile) ___tracy_emit_memory_alloc(p, size, 0);
}

pub fn free(p: [*]u8) void {
    if (builtin.profile) ___tracy_emit_memory_free(p, 0);
}

extern fn ___tracy_alloc_srcloc_name(line: u32, source: [*]const u8, source_len: usize, function: [*]const u8, function_len: usize, name: [*]const u8, name_len: usize, color: u32) u64;
extern fn ___tracy_emit_zone_begin_alloc(srcloc: u64, active: i32) ZoneCtx;
extern fn ___tracy_emit_zone_end(ctx: ZoneCtx) void;
extern fn ___tracy_emit_frame_mark(name: ?[*:0]const u8) void;
extern fn ___tracy_emit_plot(name: [*:0]const u8, value: f64) void;
extern fn ___tracy_emit_logString(severity: i8, color: i32, callstack_depth: i32, len: usize, text: [*]const u8) void;
extern fn ___tracy_set_thread_name(name: [*]const u8) void;
extern fn ___tracy_emit_memory_alloc(p: [*]u8, size: usize, secure: i32) void;
extern fn ___tracy_emit_memory_free(p: [*]u8, secure: i32) void;
