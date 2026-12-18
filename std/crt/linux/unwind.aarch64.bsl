//! 栈回溯（libgcc 的 _Unwind_Backtrace / _Unwind_GetIPInfo，std.diag.runtime.frames 调；aarch64）：顺着帧指针链往上走——
//! x29 指着这一帧的帧记录 {上一帧的 x29, 返回地址}（LLVM 在 aarch64 Linux 上默认留帧指针）。内核在信号帧里也放了帧记录，
//! 链着被打断时的 x29、pc，照常走得过去。按 .eh_frame 算的（unwind.x86_64.bsl）等 std.diag.sym.eh_frame 认 aarch64 的寄存器以后再换

const Context = struct { pc: u64 };

const end_of_stack: i32 = 5; // _URC_END_OF_STACK

// 第一帧报的是调 _Unwind_Backtrace 的那个函数里的返回地址（同 libgcc）。导出的函数有没有转接层、本体有没有并进去随优化档变：
// 入口写成裸的，进来时的 x30 就是回到调用方的地址、x29 是调用方的帧记录，交给本体
@naked
export fn _Unwind_Backtrace(callback: *fn (*Context, ?*anyopaque) i32, data: ?*anyopaque) void { // C 的原型返回 i32：本体放进 w0
    #asm(
        \\mov x2, x29
        \\mov x3, x30
        \\b bs_aarch64_backtrace
    );
}

export fn bs_aarch64_backtrace(callback: *fn (*Context, ?*anyopaque) i32, data: ?*anyopaque, caller_fp: u64, caller_pc: u64) i32 {
    var c = Context{ .pc = caller_pc };
    if (c.pc == 0 or callback(&c, data) != 0) return end_of_stack;
    var fp = caller_fp;
    while (fp != 0 and fp % 8 == 0) {
        const rec: [*]const u64 = #ptr_from_int([*]const u64, fp);
        c.pc = rec[1];
        if (c.pc == 0 or callback(&c, data) != 0) break;
        if (rec[0] <= fp) break; // 栈往低处长：上一帧的帧记录在更高的地址
        fp = rec[0];
    }
    return end_of_stack;
}

export fn _Unwind_GetIPInfo(c: *Context, before: *i32) usize {
    before.* = 0;
    return c.pc as usize;
}

export fn _Unwind_GetIP(c: *Context) usize {
    return c.pc as usize;
}
