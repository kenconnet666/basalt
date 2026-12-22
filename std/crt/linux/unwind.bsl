//! 栈回溯（libgcc 的 _Unwind_Backtrace / _Unwind_GetIPInfo，std.diag.runtime.frames 调）：顺着帧指针链往上走，帧记录里
//! 上一帧的帧指针、返回地址在哪按架构（arch.fp_link、arch.fp_ra：aarch64 在 x29 处、riscv64 在 s0 下面）。各架构默认留帧指针
//! （LLVM 的 "frame-pointer"="non-leaf"）；内核在信号帧里也放了帧记录，照常走得过去。入口 _Unwind_Backtrace 是 arch 里的裸函数，
//! 把调用方的帧指针和返回地址交给这里。x86_64 按 .eh_frame 算（unwind.x86_64.bsl）

import .arch;

const Context = struct { pc: usize };

const end_of_stack: i32 = 5; // _URC_END_OF_STACK

// 帧记录里的一个字（64 位的 8 字节、32 位的 4 字节）
fn word(at: usize, off: isize) usize {
    return #ptr_from_int(*const usize, #bit_cast(usize, #bit_cast(isize, at) + off)).*;
}

export fn bs_fp_backtrace(
    callback: *fn (*Context, ?*anyopaque) i32, data: ?*anyopaque, caller_fp: usize, caller_pc: usize
) i32 {
    var c = Context{ .pc = caller_pc };
    if (c.pc == 0 or callback(&c, data) != 0) return end_of_stack;
    var fp = caller_fp;
    while (fp != 0 and fp % #size_of(usize) == 0) {
        c.pc = word(fp, arch.fp_ra);
        if (c.pc == 0 or callback(&c, data) != 0) break;
        const up = word(fp, arch.fp_link);
        if (up <= fp) break; // 栈往低处长：上一帧的在更高的地址
        fp = up;
    }
    return end_of_stack;
}

export fn _Unwind_GetIPInfo(c: *Context, before: *i32) usize {
    before.* = 0;
    return c.pc;
}

export fn _Unwind_GetIP(c: *Context) usize {
    return c.pc;
}
