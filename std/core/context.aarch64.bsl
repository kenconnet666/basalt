//! 有栈协程的切换，AArch64 的 AAPCS64（Linux、macOS、安卓；std.md 第 3.2 节；Windows 见 context.windows-aarch64.bsl）。
//! 原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 x19～x28、x29（帧指针）、x30（返回地址）、d8～d15 和 FPCR。切换的帧从低到高（字节）：
//! 0～79 x19～x28，80 x29，88 x30，96 空着，104～167 d8～d15，168 FPCR。
//! 第一次切进去 ret 到跳板 bs_ctx_start（x19 = fn，x20 = arg，x29 = 0：帧指针的回溯到这里停）。

// 切换：把自己的栈顶存进 from，换到 to（x0 = from，x1 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\sub sp, sp, #176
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
        \\mov x9, sp
        \\str x9, [x0]
        \\mov sp, x1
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
        \\add sp, sp, #176
        \\ret
    );
}

const frame_words = 22;

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    const s = #ptr_from_int([*]usize, top - frame_words * 8);
    for i in [0..frame_words) { s[i] = 0; }
    s[0] = #int_from_ptr(f); // x19
    s[1] = if (arg) |p| #int_from_ptr(p) else 0; // x20
    const start: *fn () noreturn = bs_ctx_start;
    s[11] = #int_from_ptr(start); // x30：第一次切进来 ret 到跳板；x29（s[10]）是 0
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：x19 = fn，x20 = arg。.cfi_undefined x30：DWARF 的展开到这里停
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.cfi_undefined x30
        \\mov x0, x20
        \\blr x19
        \\brk #0
    );
}
