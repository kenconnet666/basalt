//! 有栈协程的切换，PPC64 的 ELFv2（Linux 的 ppc64le；std.md 第 3.2 节）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 r14～r31、f14～f31、v20～v31、cr2～cr4、LR 和 r2（TOC）。切换的帧 544 字节（16 对齐：stvx / lvx 按 16 字节截地址），
//! 从低到高：0～31 ELFv2 的帧头（0 是回链），32～175 r14～r31，176～319 f14～f31，320 LR，328 CR，336 TOC，344 空着，352～543 v20～v31。
//! 第一次切进去 blr 到跳板 bs_ctx_start（r14 = fn，r15 = arg；ELFv2 间接调用时 r12 要是被调的地址）。

// 切换：把自己的栈顶存进 from，换到 to（r3 = from，r4 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\stdu 1, -544(1)
        \\mflr 0
        \\std 0, 320(1)
        \\mfcr 0
        \\std 0, 328(1)
        \\std 2, 336(1)
        \\std 14, 32(1)
        \\std 15, 40(1)
        \\std 16, 48(1)
        \\std 17, 56(1)
        \\std 18, 64(1)
        \\std 19, 72(1)
        \\std 20, 80(1)
        \\std 21, 88(1)
        \\std 22, 96(1)
        \\std 23, 104(1)
        \\std 24, 112(1)
        \\std 25, 120(1)
        \\std 26, 128(1)
        \\std 27, 136(1)
        \\std 28, 144(1)
        \\std 29, 152(1)
        \\std 30, 160(1)
        \\std 31, 168(1)
        \\stfd 14, 176(1)
        \\stfd 15, 184(1)
        \\stfd 16, 192(1)
        \\stfd 17, 200(1)
        \\stfd 18, 208(1)
        \\stfd 19, 216(1)
        \\stfd 20, 224(1)
        \\stfd 21, 232(1)
        \\stfd 22, 240(1)
        \\stfd 23, 248(1)
        \\stfd 24, 256(1)
        \\stfd 25, 264(1)
        \\stfd 26, 272(1)
        \\stfd 27, 280(1)
        \\stfd 28, 288(1)
        \\stfd 29, 296(1)
        \\stfd 30, 304(1)
        \\stfd 31, 312(1)
        \\li 0, 352
        \\stvx 20, 1, 0
        \\li 0, 368
        \\stvx 21, 1, 0
        \\li 0, 384
        \\stvx 22, 1, 0
        \\li 0, 400
        \\stvx 23, 1, 0
        \\li 0, 416
        \\stvx 24, 1, 0
        \\li 0, 432
        \\stvx 25, 1, 0
        \\li 0, 448
        \\stvx 26, 1, 0
        \\li 0, 464
        \\stvx 27, 1, 0
        \\li 0, 480
        \\stvx 28, 1, 0
        \\li 0, 496
        \\stvx 29, 1, 0
        \\li 0, 512
        \\stvx 30, 1, 0
        \\li 0, 528
        \\stvx 31, 1, 0
        \\std 1, 0(3)
        \\mr 1, 4
        \\ld 0, 320(1)
        \\mtlr 0
        \\ld 0, 328(1)
        \\mtcrf 0x38, 0
        \\ld 2, 336(1)
        \\ld 14, 32(1)
        \\ld 15, 40(1)
        \\ld 16, 48(1)
        \\ld 17, 56(1)
        \\ld 18, 64(1)
        \\ld 19, 72(1)
        \\ld 20, 80(1)
        \\ld 21, 88(1)
        \\ld 22, 96(1)
        \\ld 23, 104(1)
        \\ld 24, 112(1)
        \\ld 25, 120(1)
        \\ld 26, 128(1)
        \\ld 27, 136(1)
        \\ld 28, 144(1)
        \\ld 29, 152(1)
        \\ld 30, 160(1)
        \\ld 31, 168(1)
        \\lfd 14, 176(1)
        \\lfd 15, 184(1)
        \\lfd 16, 192(1)
        \\lfd 17, 200(1)
        \\lfd 18, 208(1)
        \\lfd 19, 216(1)
        \\lfd 20, 224(1)
        \\lfd 21, 232(1)
        \\lfd 22, 240(1)
        \\lfd 23, 248(1)
        \\lfd 24, 256(1)
        \\lfd 25, 264(1)
        \\lfd 26, 272(1)
        \\lfd 27, 280(1)
        \\lfd 28, 288(1)
        \\lfd 29, 296(1)
        \\lfd 30, 304(1)
        \\lfd 31, 312(1)
        \\li 0, 352
        \\lvx 20, 1, 0
        \\li 0, 368
        \\lvx 21, 1, 0
        \\li 0, 384
        \\lvx 22, 1, 0
        \\li 0, 400
        \\lvx 23, 1, 0
        \\li 0, 416
        \\lvx 24, 1, 0
        \\li 0, 432
        \\lvx 25, 1, 0
        \\li 0, 448
        \\lvx 26, 1, 0
        \\li 0, 464
        \\lvx 27, 1, 0
        \\li 0, 480
        \\lvx 28, 1, 0
        \\li 0, 496
        \\lvx 29, 1, 0
        \\li 0, 512
        \\lvx 30, 1, 0
        \\li 0, 528
        \\lvx 31, 1, 0
        \\addi 1, 1, 544
        \\blr
    );
}

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    // 切进去以后 r1 = top - 64：跳板的帧头（被调的往里存 LR）在它上面；回链是 0（回溯到这里停）
    const s = #ptr_from_int([*]usize, top - 64 - 544);
    for i in [0 .. (64 + 544) / 8) { s[i] = 0; }
    s[32 / 8] = #int_from_ptr(f); // r14
    s[40 / 8] = if (arg) |p| #int_from_ptr(p) else 0; // r15
    const start: *fn () noreturn = bs_ctx_start;
    s[320 / 8] = #int_from_ptr(start); // LR：第一次切进来 blr 到跳板
    s[336 / 8] = #asm("mr {0}, 2", .{ .out = .{ "=r", usize }, .pure = true }); // TOC：同一个程序里都一样
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：r14 = fn，r15 = arg。.cfi_undefined 65（LR）：展开到这里停
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.cfi_undefined 65
        \\mr 3, 15
        \\mr 12, 14
        \\mtctr 12
        \\bctrl
        \\trap
    );
}
