//! 栈回溯（libgcc 的 _Unwind_Backtrace / _Unwind_GetIPInfo，std.diag.runtime.frames 调），mips64el：按程序的 .eh_frame 一帧帧往上算
//! （同 unwind.x86_64.bsl；std.diag.sym.eh_frame）。MIPS 的帧指针指着帧底，返回地址存在哪要看帧多大，顺着帧指针走不通；
//! 寄存器号：sp 是 29、fp 是 30，返回地址的列（$31）在 CIE 里，叶子函数的返回地址还在 $31（Regs.lr）。
//! 信号帧不跨（内核的蹦床没有 CFI）：崩溃时的调用栈从被打断时的寄存器起算（std.diag.runtime.crash）。

import std.diag.sym.eh_frame;
import std.diag.sym.unwind.{Mem};
import .sys.{eh_frame_hdr, load_bias};

const Context = struct { regs: eh_frame.Regs };

const end_of_stack: i32 = 5; // _URC_END_OF_STACK

fn read_self(ctx: ?*anyopaque, addr: u64, out: []u8) bool {
    _ = ctx;
    if (addr == 0 or addr % 8 != 0) return false;
    const src: [*]const u8 = #ptr_from_int([*]const u8, addr);
    for i in [0..out.len) { out[i] = src[i]; }
    return true;
}

// 程序的 .eh_frame：只算一次（同 unwind.x86_64.bsl）
var cached: ?eh_frame.Section = null;
var cached_ready: u32 = 0;

fn section() ?eh_frame.Section {
    if (#atomic_load(&cached_ready, .acquire) == 1) return cached;
    const hdr = eh_frame_hdr();
    cached = if (hdr != 0) eh_frame.from_eh_frame_hdr(hdr, load_bias, 29, 30) else null;
    #atomic_store(&cached_ready, 1, .release);
    return cached;
}

// 第一帧报的是调 _Unwind_Backtrace 的那个函数里的返回地址（同 libgcc）：从这里起先走过自己（.impl）和导出的转接层
export fn _Unwind_Backtrace(callback: *fn (*Context, ?*anyopaque) i32, data: ?*anyopaque) i32 {
    const s = section() ?? return end_of_stack;
    const m = Mem{ .ctx = null, .read = read_self };
    var c = Context{ .regs = .{
        .rip = #asm(
            \\.set push
            \\.set noreorder
            \\bal 1f
            \\nop
            \\1:
            \\move {0}, $31
            \\.set pop
            , .{ .out = .{ "=r", u64 }, .clobber = .{"$31"} }),
        .rsp = #asm("move {0}, $sp", .{ .out = .{ "=r", u64 } }),
        .rbp = #asm("move {0}, $fp", .{ .out = .{ "=r", u64 } }),
    } };
    if (!eh_frame.step(s, m, &c.regs, false) or !eh_frame.step(s, m, &c.regs, true)) return end_of_stack;
    while (true) {
        if (callback(&c, data) != 0) return end_of_stack;
        if (!eh_frame.step(s, m, &c.regs, true)) return end_of_stack;
    }
}

// 从给定的寄存器（崩溃时被打断的那一帧）起往上走：pc 本身是出事的指令，后面的是返回地址
export fn bs_eh_backtrace(
    callback: *fn (*Context, ?*anyopaque) i32, data: ?*anyopaque, pc: u64, sp: u64, fp: u64, ra: u64
) i32 {
    const s = section() ?? return end_of_stack;
    const m = Mem{ .ctx = null, .read = read_self };
    var c = Context{ .regs = .{ .rip = pc, .rsp = sp, .rbp = fp, .lr = ra } };
    if (callback(&c, data) != 0) return end_of_stack;
    if (!eh_frame.step(s, m, &c.regs, false)) return end_of_stack;
    while (true) {
        if (callback(&c, data) != 0) return end_of_stack;
        if (!eh_frame.step(s, m, &c.regs, true)) return end_of_stack;
    }
}

export fn _Unwind_GetIPInfo(c: *Context, before: *i32) usize {
    before.* = 0;
    return c.regs.rip as usize;
}

export fn _Unwind_GetIP(c: *Context) usize {
    return c.regs.rip as usize;
}
