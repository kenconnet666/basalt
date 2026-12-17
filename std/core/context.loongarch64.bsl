//! 有栈协程的切换，LoongArch 的 LP64D（Linux；std.md 第 3.2 节）。原来在运行时的 C 里，自举时搬过来（自己定的，2026-12-17）。
//!
//! 被调用方保存的是 s0～s8（r23～r31）、fp（r22）、ra、sp 和 fs0～fs7（f24～f31）。切换的帧从低到高（字节）：
//! 0～71 s0～s8，72 fp，80 ra，88 空着，96～159 fs0～fs7。第一次切进去 ret 到跳板 bs_ctx_start（s1 = fn，s2 = arg，fp = 0：帧指针的回溯到这里停）。

// 切换：把自己的栈顶存进 from，换到 to（a0 = from，a1 = to）
@naked
pub fn context_switch(from: *?*anyopaque, to: *anyopaque) void {
    #asm(
        \\addi.d $sp, $sp, -160
        \\st.d $s0, $sp, 0
        \\st.d $s1, $sp, 8
        \\st.d $s2, $sp, 16
        \\st.d $s3, $sp, 24
        \\st.d $s4, $sp, 32
        \\st.d $s5, $sp, 40
        \\st.d $s6, $sp, 48
        \\st.d $s7, $sp, 56
        \\st.d $s8, $sp, 64
        \\st.d $fp, $sp, 72
        \\st.d $ra, $sp, 80
        \\fst.d $fs0, $sp, 96
        \\fst.d $fs1, $sp, 104
        \\fst.d $fs2, $sp, 112
        \\fst.d $fs3, $sp, 120
        \\fst.d $fs4, $sp, 128
        \\fst.d $fs5, $sp, 136
        \\fst.d $fs6, $sp, 144
        \\fst.d $fs7, $sp, 152
        \\st.d $sp, $a0, 0
        \\move $sp, $a1
        \\ld.d $s0, $sp, 0
        \\ld.d $s1, $sp, 8
        \\ld.d $s2, $sp, 16
        \\ld.d $s3, $sp, 24
        \\ld.d $s4, $sp, 32
        \\ld.d $s5, $sp, 40
        \\ld.d $s6, $sp, 48
        \\ld.d $s7, $sp, 56
        \\ld.d $s8, $sp, 64
        \\ld.d $fp, $sp, 72
        \\ld.d $ra, $sp, 80
        \\fld.d $fs0, $sp, 96
        \\fld.d $fs1, $sp, 104
        \\fld.d $fs2, $sp, 112
        \\fld.d $fs3, $sp, 120
        \\fld.d $fs4, $sp, 128
        \\fld.d $fs5, $sp, 136
        \\fld.d $fs6, $sp, 144
        \\fld.d $fs7, $sp, 152
        \\addi.d $sp, $sp, 160
        \\jr $ra
    );
}

const frame_words = 20;

// 在 at 往下排好第一次切进去的帧，返回它的栈顶（给 context_switch 的 to）
pub fn context_make(st: *const Stack, at: [*]u8, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque {
    _ = st; // 只有 Windows 用（TEB 里的栈范围）
    const top = #int_from_ptr(at) & ~(15 as usize);
    const s = #ptr_from_int([*]usize, top - frame_words * 8);
    for i in [0..frame_words) { s[i] = 0; }
    s[1] = #int_from_ptr(f); // s1
    s[2] = if (arg) |p| #int_from_ptr(p) else 0; // s2
    const start: *fn () noreturn = bs_ctx_start;
    s[10] = #int_from_ptr(start); // ra：第一次切进来 ret 到跳板；fp（s[9]）是 0
    return #ptr_from_int(*anyopaque, #int_from_ptr(s));
}

// 只有 Windows 的帧里有 StackLimit
pub fn context_limit(sp: ?*anyopaque) ?[*]u8 {
    _ = sp;
    return null;
}

// 协程最底下那层：s1 = fn，s2 = arg。.cfi_undefined 1（ra）：展开到这里停
@naked
fn bs_ctx_start() noreturn {
    #asm(
        \\.cfi_undefined 1
        \\move $a0, $s2
        \\jirl $ra, $s1, 0
        \\break 0
    );
}
