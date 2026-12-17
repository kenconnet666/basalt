//! 有栈协程的切换，32 位 ARM 的 AAPCS（Linux 的 armhf；std.md 第 3.2 节）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 r4～r11、sp，还有 VFP 的 d8～d15（同 Boost.Context 的 jump_arm_aapcs_elf_gas.S：FPSCR 不存）。
//! 切换时自己的栈上从下往上：d8～d15（64 字节）、4 字节的垫子（栈按 8 对齐）、r4～r11、返回地址。
//! 第一次切进去 pop 到跳板 bs_ctx_start（r4 = fn，r5 = arg）。跳板没有展开信息（编译器给它标 .cantunwind）：回溯到这里停。

// 切换：把自己的栈顶存进 from，换到 to（r0 = from，r1 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\push {{r4-r11, lr}}
        \\sub sp, sp, #4
        \\vpush {{d8-d15}}
        \\str sp, [r0]
        \\mov sp, r1
        \\vpop {{d8-d15}}
        \\add sp, sp, #4
        \\pop {{r4-r11, pc}}
    );
}

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    // 切进去以后弹掉 d8～d15、垫子、r4～r11 和返回地址：sp = top（8 对齐，跳板照 AAPCS 调 fn）
    const w = #ptr_from_int([*]u32, top - 104);
    for i in [0..26) { w[i] = 0; }
    w[17] = #int_from_ptr(f) as u32; // r4
    w[18] = if (arg) |p| #int_from_ptr(p) as u32 else 0; // r5
    const start: *fn () noreturn = bs_ctx_start;
    w[25] = #int_from_ptr(start) as u32; // 返回地址：第一次切进来 pop 到跳板
    return #ptr_from_int(*anyopaque, #int_from_ptr(w));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：r4 = fn，r5 = arg
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\mov r0, r5
        \\blx r4
        \\udf #0
    );
}
