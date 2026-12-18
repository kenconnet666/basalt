//! 有栈协程的切换，RISC-V 的 LP64D（Linux；std.md 第 3.2 节）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 s0～s11、ra、sp 和 fs0～fs11（fcsr 的舍入方式不存：同 minicoro、boost.context）。切换的帧从低到高（字节）：
//! 0～95 s0～s11，96 ra，104 空着，112～207 fs0～fs11。第一次切进去 ret 到跳板 bs_ctx_start（s1 = fn，s2 = arg，s0 = 0：帧指针的回溯到这里停）。

// 切换：把自己的栈顶存进 from，换到 to（a0 = from，a1 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\addi sp, sp, -208
        \\sd s0, 0(sp)
        \\sd s1, 8(sp)
        \\sd s2, 16(sp)
        \\sd s3, 24(sp)
        \\sd s4, 32(sp)
        \\sd s5, 40(sp)
        \\sd s6, 48(sp)
        \\sd s7, 56(sp)
        \\sd s8, 64(sp)
        \\sd s9, 72(sp)
        \\sd s10, 80(sp)
        \\sd s11, 88(sp)
        \\sd ra, 96(sp)
        \\fsd fs0, 112(sp)
        \\fsd fs1, 120(sp)
        \\fsd fs2, 128(sp)
        \\fsd fs3, 136(sp)
        \\fsd fs4, 144(sp)
        \\fsd fs5, 152(sp)
        \\fsd fs6, 160(sp)
        \\fsd fs7, 168(sp)
        \\fsd fs8, 176(sp)
        \\fsd fs9, 184(sp)
        \\fsd fs10, 192(sp)
        \\fsd fs11, 200(sp)
        \\sd sp, 0(a0)
        \\mv sp, a1
        \\ld s0, 0(sp)
        \\ld s1, 8(sp)
        \\ld s2, 16(sp)
        \\ld s3, 24(sp)
        \\ld s4, 32(sp)
        \\ld s5, 40(sp)
        \\ld s6, 48(sp)
        \\ld s7, 56(sp)
        \\ld s8, 64(sp)
        \\ld s9, 72(sp)
        \\ld s10, 80(sp)
        \\ld s11, 88(sp)
        \\ld ra, 96(sp)
        \\fld fs0, 112(sp)
        \\fld fs1, 120(sp)
        \\fld fs2, 128(sp)
        \\fld fs3, 136(sp)
        \\fld fs4, 144(sp)
        \\fld fs5, 152(sp)
        \\fld fs6, 160(sp)
        \\fld fs7, 168(sp)
        \\fld fs8, 176(sp)
        \\fld fs9, 184(sp)
        \\fld fs10, 192(sp)
        \\fld fs11, 200(sp)
        \\addi sp, sp, 208
        \\ret
    );
}

const frame_words = 26;

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    const s = #ptr_from_int([*]usize, top - frame_words * 8);
    for i in [0..frame_words) { s[i] = 0; }
    s[1] = #int_from_ptr(f); // s1
    s[2] = if (arg) |p| #int_from_ptr(p) else 0; // s2
    const start: *fn () noreturn = bs_ctx_start;
    s[12] = #int_from_ptr(start); // ra：第一次切进来 ret 到跳板；s0（s[0]）是 0
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：s1 = fn，s2 = arg。.cfi_undefined ra：展开到这里停
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.cfi_undefined ra
        \\mv a0, s2
        \\jalr s1
        \\unimp
    );
}
