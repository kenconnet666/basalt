//! 有栈协程的切换，MIPS 的 N64（Linux 的 mips64el；std.md 第 3.2 节）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 $16～$23（s0～s7）、$28（gp）、$30（fp）、$31（ra）、$f24～$f31（FR=1，64 位的浮点寄存器）。
//! 切换的帧 160 字节（栈按 16 对齐）：0～63 s0～s7，64 gp，72 fp，80 ra，88～151 $f24～$f31，152 空着。
//! 第一次切进去 jr 到跳板 bs_ctx_start（s0 = fn，s1 = arg；PIC 的调用约定要 $25 = 被调的地址）。延迟槽自己填（.set noreorder）。

// 切换：把自己的栈顶存进 from，换到 to（$4 = from，$5 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\.set push
        \\.set noreorder
        \\.set nomacro
        \\daddiu $sp, $sp, -160
        \\sd $16, 0($sp)
        \\sd $17, 8($sp)
        \\sd $18, 16($sp)
        \\sd $19, 24($sp)
        \\sd $20, 32($sp)
        \\sd $21, 40($sp)
        \\sd $22, 48($sp)
        \\sd $23, 56($sp)
        \\sd $28, 64($sp)
        \\sd $30, 72($sp)
        \\sd $31, 80($sp)
        \\sdc1 $f24, 88($sp)
        \\sdc1 $f25, 96($sp)
        \\sdc1 $f26, 104($sp)
        \\sdc1 $f27, 112($sp)
        \\sdc1 $f28, 120($sp)
        \\sdc1 $f29, 128($sp)
        \\sdc1 $f30, 136($sp)
        \\sdc1 $f31, 144($sp)
        \\sd $sp, 0($4)
        \\move $sp, $5
        \\ld $16, 0($sp)
        \\ld $17, 8($sp)
        \\ld $18, 16($sp)
        \\ld $19, 24($sp)
        \\ld $20, 32($sp)
        \\ld $21, 40($sp)
        \\ld $22, 48($sp)
        \\ld $23, 56($sp)
        \\ld $28, 64($sp)
        \\ld $30, 72($sp)
        \\ld $31, 80($sp)
        \\ldc1 $f24, 88($sp)
        \\ldc1 $f25, 96($sp)
        \\ldc1 $f26, 104($sp)
        \\ldc1 $f27, 112($sp)
        \\ldc1 $f28, 120($sp)
        \\ldc1 $f29, 128($sp)
        \\ldc1 $f30, 136($sp)
        \\ldc1 $f31, 144($sp)
        \\jr $31
        \\daddiu $sp, $sp, 160
        \\.set pop
    );
}

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    const s = #ptr_from_int([*]usize, top - 160);
    for i in [0 .. 160 / 8) { s[i] = 0; }
    s[0] = #int_from_ptr(f); // s0
    s[1] = if (arg) |p| #int_from_ptr(p) else 0; // s1
    s[8] = #asm("move {0}, $28", .{ .out = .{ "=r", usize }, .pure = true }); // gp：同一个程序里都一样
    const start: *fn () noreturn = bs_ctx_start;
    s[10] = #int_from_ptr(start); // ra：第一次切进来 jr 到跳板
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：s0 = fn，s1 = arg。.cfi_undefined $31（ra）：展开到这里停；fn 不返回
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.set push
        \\.set noreorder
        \\.cfi_undefined $31
        \\move $25, $16
        \\jalr $25
        \\move $4, $17
        \\break
        \\.set pop
    );
}
