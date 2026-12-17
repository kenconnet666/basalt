//! 有栈协程的切换，i386 的 System V（Linux；std.md 第 3.2 节）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 参数在栈上；被调用方保存的是 ebx、esi、edi、ebp，还有 MXCSR、x87 控制字。切换时自己的栈上从下往上：
//! MXCSR、x87 控制字、edi、esi、ebx、ebp、返回地址。第一次切进去 ret 到跳板 bs_ctx_start（esi = fn，edi = arg），压了参数以后 call 时栈按 16 对齐。

// 切换：把自己的栈顶存进 from，换到 to（[esp+4] = from，[esp+8] = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\movl 4(%esp), %eax
        \\movl 8(%esp), %edx
        \\pushl %ebp
        \\pushl %ebx
        \\pushl %esi
        \\pushl %edi
        \\subl $8, %esp
        \\stmxcsr (%esp)
        \\fnstcw 4(%esp)
        \\movl %esp, (%eax)
        \\movl %edx, %esp
        \\ldmxcsr (%esp)
        \\fldcw 4(%esp)
        \\addl $8, %esp
        \\popl %edi
        \\popl %esi
        \\popl %ebx
        \\popl %ebp
        \\ret
    );
}

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    // 切进去以后：弹掉 24 字节、ret 弹掉返回地址，跳板压参数后 esp = top - 16（call 时 16 对齐）
    const w = #ptr_from_int([*]u32, top - 40);
    for i in [0..10) { w[i] = 0; }
    w[0] = 0x1F80; // MXCSR 的默认值
    w[1] = 0x037F; // x87 控制字的默认值（Linux）
    w[2] = if (arg) |p| #int_from_ptr(p) as u32 else 0; // edi
    w[3] = #int_from_ptr(f) as u32; // esi
    const start: *fn () noreturn = bs_ctx_start;
    w[6] = #int_from_ptr(start) as u32; // 返回地址：第一次切进来 ret 到跳板
    return #ptr_from_int(*anyopaque, #int_from_ptr(w));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：esi = fn，edi = arg。.cfi_undefined eip：展开到这里停
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.cfi_undefined %eip
        \\pushl %edi
        \\calll *%esi
        \\ud2
    );
}
