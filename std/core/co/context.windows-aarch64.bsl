//! 有栈协程的切换，Windows 的 ARM64（std.md 第 3.2 节；别的系统见 context.aarch64.bsl）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 x19～x28、x29（帧指针）、x30（返回地址）、d8～d15 和 FPCR；另外存 TEB（x18 指着）里的栈范围、FiberData
//! 和栈的保证量（同 x64 那份：C++ 异常、SEH 展开、栈的按需提交看它们）。切换的帧从低到高（字节）：
//! 0～79 x19～x28，80 x29，88 x30，96 空着，104～167 d8～d15，168 FPCR，176 StackBase，184 StackLimit，192 DeallocationStack，
//! 200 FiberData，208 GuaranteedStackBytes，216 空着。第一次切进去 ret 到跳板 bs_ctx_start（x19 = fn，x20 = arg，x29 = 0）。

// 切换：把自己的栈顶存进 from，换到 to（x0 = from，x1 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\sub sp, sp, #224
        \\stp x19, x20, [sp, #0]
        \\stp x21, x22, [sp, #16]
        \\stp x23, x24, [sp, #32]
        \\stp x25, x26, [sp, #48]
        \\stp x27, x28, [sp, #64]
        \\stp x29, x30, [sp, #80]
        \\stp d8, d9, [sp, #104]
        \\stp d10, d11, [sp, #120]
        \\stp d12, d13, [sp, #136]
        \\stp d14, d15, [sp, #152]
        \\mrs x9, fpcr
        \\str x9, [sp, #168]
        \\ldr x9, [x18, #0x08]
        \\ldr x10, [x18, #0x10]
        \\stp x9, x10, [sp, #176]
        \\ldr x9, [x18, #0x1478]
        \\ldr x10, [x18, #0x20]
        \\stp x9, x10, [sp, #192]
        \\ldr x9, [x18, #0x1748]
        \\str x9, [sp, #208]
        \\mov x9, sp
        \\str x9, [x0]
        \\mov sp, x1
        \\ldp x9, x10, [sp, #176]
        \\str x9, [x18, #0x08]
        \\str x10, [x18, #0x10]
        \\ldp x9, x10, [sp, #192]
        \\str x9, [x18, #0x1478]
        \\str x10, [x18, #0x20]
        \\ldr x9, [sp, #208]
        \\str x9, [x18, #0x1748]
        \\ldr x9, [sp, #168]
        \\msr fpcr, x9
        \\ldp d8, d9, [sp, #104]
        \\ldp d10, d11, [sp, #120]
        \\ldp d12, d13, [sp, #136]
        \\ldp d14, d15, [sp, #152]
        \\ldp x19, x20, [sp, #0]
        \\ldp x21, x22, [sp, #16]
        \\ldp x23, x24, [sp, #32]
        \\ldp x25, x26, [sp, #48]
        \\ldp x27, x28, [sp, #64]
        \\ldp x29, x30, [sp, #80]
        \\add sp, sp, #224
        \\ret
    );
}

const frame_words = 28;
const slot_limit = 23; // StackLimit：提交到哪（按需提交，内核往下挪保护页时改它）

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    const top = #int_from_ptr(at) & ~(15 as usize);
    const s = #ptr_from_int([*]usize, top - frame_words * 8);
    for i in [0..frame_words) { s[i] = 0; }
    s[0] = #int_from_ptr(f); // x19
    s[1] = if (arg) |p| #int_from_ptr(p) else 0; // x20
    const start: *fn () noreturn = bs_ctx_start;
    s[11] = #int_from_ptr(start); // x30：第一次切进来 ret 到跳板；x29（s[10]）是 0
    s[22] = #int_from_ptr(st.lo) + st.size; // StackBase
    s[slot_limit] = #int_from_ptr(st.limit);
    s[24] = #int_from_ptr(st.base); // DeallocationStack：保留的起点
    s[25] = #asm("ldr {0}, [x18, #0x20]", .{ .out = .{ "=r", usize }, .pure = true }); // TEB 的 FiberData：沿用当前线程的
    s[26] = st.guarantee; // GuaranteedStackBytes
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 协程做完时最后的帧里 StackLimit 是多少：用到哪提交到哪（栈缓存再拿出来时照它）
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    const s = #ptr_from_int([*]const usize, #int_from_ptr(sp ?? return null));
    return #ptr_from_int([*]u8, s[slot_limit]);
}

// 协程最底下那层：x19 = fn，x20 = arg，x29 = 0（帧指针的回溯到这里停）。带 SEH 的处理（同 x64 那份、系统 CreateFiber 的 BaseFiberStart）：
// 协程里出的事（栈溢出、访问违例）沿着它的栈找不到处理的，到这里交给顶层的过滤器（崩溃处理）——线程入口那层不在协程的栈上
// （2026-12-17 之前没有：GitHub CI 的 run/co_stack_overflow 在 ARM64 上进程直接被杀，没有崩溃报告）。
// 序言把 x29、x30 存成 0：展开到这一层再往上是 0，到头。导出：.seh_proc 要按名字指它自己；处理函数当 "X" 的输入，{0} 打出它的符号（AArch64 没有 x86 的 P 修饰）
@naked
export fn bs_ctx_start() noreturn {
    #asm(
        \\.seh_proc bs_ctx_start
        \\.seh_handler {0}, @except
        \\mov x30, xzr
        \\.seh_nop
        \\stp x29, x30, [sp, #-16]!
        \\.seh_save_fplr_x 16
        \\.seh_endprologue
        \\mov x0, x20
        \\blr x19
        \\brk #0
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
