//! 有栈协程的切换（std.md 第 3.2 节）：x86_64 已经用 basalt 写了（context.x86_64.bsl、context.windows-x86_64.bsl），
//! 别的架构暂时还调运行时 C 里的那份（basalt_rt.c 的 bs_ctx_*，按架构的汇编），一个一个搬过来。

extern fn bs_ctx_make(s: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque;
extern fn bs_ctx_switch(from: *?*anyopaque, to: ?*anyopaque) void;
extern fn bs_ctx_stack_limit(sp: ?*anyopaque) ?[*]u8;

// 切换：把自己的栈顶存进 from，换到 to
@inline(.always)
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    bs_ctx_switch(from, to);
}

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    return bs_ctx_make(st, at, f, arg);
}

// 协程做完时最后的帧里 StackLimit 是多少（只有 Windows 有）
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    return bs_ctx_stack_limit(sp);
}
