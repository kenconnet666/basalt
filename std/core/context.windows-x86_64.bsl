//! 有栈协程的切换，Win64（std.md 第 3.2 节；其他架构见 context.bsl）。参考 minicoro、boost.context，原来在运行时的 C 里，
//! 自举时搬过来（自己定的，2026-12-17）。
//!
//! 切换把被调用方保存的寄存器压在当前的栈上、只换 rsp：rbp rbx rdi rsi r12～r15、xmm6～15、MXCSR 和 x87 控制字，
//! 另外是 TEB 里的栈范围、FiberData 和栈的保证量（C++ 异常、SEH 展开、按需提交的栈看它们）。
//! 第一次切进去时弹出来的是 context_make 排好的样子：ret 到跳板 bs_ctx_start，它调 fn(arg)（fn 不返回）。

// 切换：把自己的栈顶存进 from，换到 to（rcx = from，rdx = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\pushq %rbp
        \\pushq %rbx
        \\pushq %rdi
        \\pushq %rsi
        \\pushq %r12
        \\pushq %r13
        \\pushq %r14
        \\pushq %r15
        \\subq $168, %rsp
        \\movups %xmm6, 0(%rsp)
        \\movups %xmm7, 16(%rsp)
        \\movups %xmm8, 32(%rsp)
        \\movups %xmm9, 48(%rsp)
        \\movups %xmm10, 64(%rsp)
        \\movups %xmm11, 80(%rsp)
        \\movups %xmm12, 96(%rsp)
        \\movups %xmm13, 112(%rsp)
        \\movups %xmm14, 128(%rsp)
        \\movups %xmm15, 144(%rsp)
        \\stmxcsr 160(%rsp)
        \\fnstcw 164(%rsp)
        \\movq %gs:0x30, %r10
        \\pushq 0x08(%r10)
        \\pushq 0x10(%r10)
        \\pushq 0x1478(%r10)
        \\pushq 0x20(%r10)
        \\pushq 0x1748(%r10)
        \\movq %rsp, (%rcx)
        \\movq %rdx, %rsp
        \\movq %gs:0x30, %r10
        \\popq 0x1748(%r10)
        \\popq 0x20(%r10)
        \\popq 0x1478(%r10)
        \\popq 0x10(%r10)
        \\popq 0x08(%r10)
        \\movups 0(%rsp), %xmm6
        \\movups 16(%rsp), %xmm7
        \\movups 32(%rsp), %xmm8
        \\movups 48(%rsp), %xmm9
        \\movups 64(%rsp), %xmm10
        \\movups 80(%rsp), %xmm11
        \\movups 96(%rsp), %xmm12
        \\movups 112(%rsp), %xmm13
        \\movups 128(%rsp), %xmm14
        \\movups 144(%rsp), %xmm15
        \\ldmxcsr 160(%rsp)
        \\fldcw 164(%rsp)
        \\addq $168, %rsp
        \\popq %r15
        \\popq %r14
        \\popq %r13
        \\popq %r12
        \\popq %rsi
        \\popq %rdi
        \\popq %rbx
        \\popq %rbp
        \\ret
    );
}

// 帧里的格子（从低往高数，每格 8 字节）：TEB 的五样、168 字节的 xmm6～15 / MXCSR / 控制字、r15 r14 r13 r12 rsi rdi rbx rbp、返回地址
const slot_guarantee = 0; // GuaranteedStackBytes
const slot_fiber_data = 1;
const slot_deallocation = 2; // DeallocationStack：保留的起点
const slot_limit = 3; // StackLimit：提交到哪（按需提交，内核往下挪保护页时改它）
const slot_base = 4; // StackBase
const slot_mxcsr = 25; // MXCSR（低 32 位）、x87 控制字（高 32 位）
const slot_r13 = 28;
const slot_r12 = 29;
const slot_return = 34;
const frame_slots = 36; // 再加上跳板的返回地址 0（在 top - 8：进跳板时 rsp ≡ 8 mod 16，同普通的函数入口）

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    const top = #int_from_ptr(at) & ~(15 as usize);
    const s = #ptr_from_int([*]usize, top - frame_slots * 8);
    for i in [0..frame_slots) { s[i] = 0; }
    s[slot_guarantee] = st.guarantee;
    s[slot_fiber_data] = #asm("movq %gs:0x20, {0}", .{ .out = .{ "=r", usize }, .pure = true }); // TEB 的 FiberData：沿用当前线程的
    s[slot_deallocation] = #int_from_ptr(st.base);
    s[slot_limit] = #int_from_ptr(st.limit);
    s[slot_base] = #int_from_ptr(st.lo) + st.size;
    s[slot_mxcsr] = 0x1F80 | (0x027F << 32); // Win64 的默认值
    s[slot_r13] = if (arg) |p| #int_from_ptr(p) else 0;
    s[slot_r12] = #int_from_ptr(f);
    const start: *fn () noreturn = bs_ctx_start;
    s[slot_return] = #int_from_ptr(start);
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 协程做完时最后的帧里 StackLimit 是多少：用到哪提交到哪（栈缓存再拿出来时照它）
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    const s = #ptr_from_int([*]const usize, #int_from_ptr(sp ?? return null));
    return #ptr_from_int([*]u8, s[slot_limit]);
}

// 协程最底下那层：进来时 [rsp] = 0（展开到这里停），r12 = fn，r13 = arg。带 SEH 的处理（同系统 CreateFiber 的 BaseFiberStart）：
// 协程里出的事（栈溢出、访问违例）沿着它的栈找不到处理的，到这里交给顶层的过滤器（崩溃处理）——线程入口那层不在协程的栈上。
// 导出：.seh_proc 要按名字指它自己；处理函数当 "X" 的输入（{0:P} 打出它的符号），编译器看得见这个引用
@naked
export fn bs_ctx_start() noreturn {
    #asm(
        \\.seh_proc bs_ctx_start
        \\.seh_handler {0:P}, @except
        \\subq $40, %rsp
        \\.seh_stackalloc 40
        \\.seh_endprologue
        \\movq %r13, %rcx
        \\callq *%r12
        \\ud2
        \\.seh_endproc
        , .{ .in = .{.{ "X", ctx_handler }} });
}

extern fn UnhandledExceptionFilter(pointers: *const [2]?*anyopaque) i32;

const continue_search = 1; // ExceptionContinueSearch
const unwinding = 0x6; // EXCEPTION_UNWINDING | EXCEPTION_EXIT_UNWIND

// bs_ctx_start 的 SEH 处理：找处理时交给顶层的过滤器（它报崩溃），展开时不管。rec 是 EXCEPTION_RECORD（第二个字是 ExceptionFlags）
fn ctx_handler(rec: *anyopaque, frame: ?*anyopaque, ctx: ?*anyopaque, dispatch: ?*anyopaque) i32 {
    _ = frame;
    _ = dispatch;
    if ((rec as [*]const u32)[1] & unwinding != 0) return continue_search;
    const pointers = [2]?*anyopaque{ rec, ctx };
    _ = UnhandledExceptionFilter(&pointers);
    return continue_search;
}
