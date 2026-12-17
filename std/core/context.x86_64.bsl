//! 有栈协程的切换，x86_64 System V（Linux、macOS、安卓……；std.md 第 3.2 节；Win64 见 context.windows-x86_64.bsl，其他架构见 context.bsl）。
//! 参考 minicoro、boost.context，原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 切换把被调用方保存的寄存器（rbp rbx r12～r15、MXCSR 和 x87 控制字）压在当前的栈上、只换 rsp。
//! 第一次切进去时弹出来的是 context_make 排好的样子：ret 到跳板 bs_ctx_start，它调 fn(arg)（fn 不返回）。

// 切换：把自己的栈顶存进 from，换到 to（rdi = from，rsi = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\pushq %rbp
        \\pushq %rbx
        \\pushq %r12
        \\pushq %r13
        \\pushq %r14
        \\pushq %r15
        \\subq $8, %rsp
        \\stmxcsr (%rsp)
        \\fnstcw 4(%rsp)
        \\movq %rsp, (%rdi)
        \\movq %rsi, %rsp
        \\ldmxcsr (%rsp)
        \\fldcw 4(%rsp)
        \\addq $8, %rsp
        \\popq %r15
        \\popq %r14
        \\popq %r13
        \\popq %r12
        \\popq %rbx
        \\popq %rbp
        \\ret
    );
}

// 帧里的格子（从低往高数，每格 8 字节）：MXCSR 和 x87 控制字、r15 r14 r13 r12 rbx rbp、返回地址
const slot_mxcsr = 0; // MXCSR（低 32 位）、x87 控制字（高 32 位）
const slot_r13 = 3;
const slot_r12 = 4;
const slot_return = 7;
const frame_slots = 9; // 再加上跳板的返回地址 0（在 top - 8）

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    const s = #ptr_from_int([*]usize, top - frame_slots * 8);
    for i in [0..frame_slots) { s[i] = 0; }
    s[slot_mxcsr] = 0x1F80 | (0x037F << 32); // System V 的默认值
    s[slot_r13] = if (arg) |p| #int_from_ptr(p) else 0;
    s[slot_r12] = #int_from_ptr(f);
    const start: *fn () noreturn = bs_ctx_start;
    s[slot_return] = #int_from_ptr(start);
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：r12 = fn，r13 = arg。.cfi_undefined rip：展开（调试器、panic 的回溯）到这里停
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.cfi_undefined %rip
        \\movq %r13, %rdi
        \\subq $8, %rsp
        \\callq *%r12
        \\ud2
    );
}
