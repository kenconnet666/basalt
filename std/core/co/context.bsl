//! 有栈协程的切换（std.md 第 3.2 节）：各架构一份，basalt 的裸函数加汇编（context.<架构>.bsl、Windows 的 context.windows-<架构>.bsl），
//! 2026-12-17 从运行时的 C 搬过来。这一份是哪个架构都对不上的目标（裸机、GPU）：没有有栈协程，用到就 panic。

// 切换：把自己的栈顶存进 from，换到 to
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    _ = from;
    _ = to;
    unsupported();
}

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st;
    _ = at;
    _ = f;
    _ = arg;
    unsupported();
}

// 协程做完时最后的帧里 StackLimit 是多少（只有 Windows 有）
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

fn unsupported() noreturn {
    #panic("std.core.co: this target has no stackful coroutines");
}
