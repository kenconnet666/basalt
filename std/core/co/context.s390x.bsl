//! 有栈协程的切换，s390x 的 ELF ABI（Linux；std.md 第 3.2 节）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 r6～r15（r14 是返回地址、r15 是 sp）、f8～f15；访问寄存器 a0 / a1 是线程指针，不换（协程换线程时跟着线程走）。
//! 切换的帧 144 字节：0～71 r6～r14，72～135 f8～f15，136 空着。调用方要在 sp 上给被调的留 160 字节的寄存器保存区：
//! 第一次切进去时 sp = 栈顶 - 160，br 到跳板 bs_ctx_start（r6 = fn，r7 = arg）。

// 切换：把自己的栈顶存进 from，换到 to（r2 = from，r3 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\aghi %r15, -144
        \\stmg %r6, %r14, 0(%r15)
        \\std %f8, 72(%r15)
        \\std %f9, 80(%r15)
        \\std %f10, 88(%r15)
        \\std %f11, 96(%r15)
        \\std %f12, 104(%r15)
        \\std %f13, 112(%r15)
        \\std %f14, 120(%r15)
        \\std %f15, 128(%r15)
        \\stg %r15, 0(%r2)
        \\lgr %r15, %r3
        \\lmg %r6, %r14, 0(%r15)
        \\ld %f8, 72(%r15)
        \\ld %f9, 80(%r15)
        \\ld %f10, 88(%r15)
        \\ld %f11, 96(%r15)
        \\ld %f12, 104(%r15)
        \\ld %f13, 112(%r15)
        \\ld %f14, 120(%r15)
        \\ld %f15, 128(%r15)
        \\aghi %r15, 144
        \\br %r14
    );
}

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    // 切进去以后 sp = top - 160：给跳板调的 fn 留的寄存器保存区（回链是 0：回溯到这里停）
    const s = #ptr_from_int([*]usize, top - 160 - 144);
    for i in [0 .. (160 + 144) / 8) { s[i] = 0; }
    s[0] = #int_from_ptr(f); // r6
    s[1] = if (arg) |p| #int_from_ptr(p) else 0; // r7
    const start: *fn () noreturn = bs_ctx_start;
    s[8] = #int_from_ptr(start); // r14：第一次切进来 br 到跳板
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：r6 = fn，r7 = arg。.cfi_undefined %r14（返回地址）：展开到这里停；fn 不返回，0 是非法指令
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.cfi_undefined %r14
        \\lgr %r2, %r7
        \\basr %r14, %r6
        \\.word 0
    );
}
