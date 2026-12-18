//! 不链 C 库的 Linux 程序里和架构有关的（riscv64）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/riscv64/、
//! src/thread/riscv64/（clone.s、__unmapself.s）、crt/riscv64/crti.s；系统调用号是通用的那套（syscalls.bsl）。

import .syscalls.{Sys};

// 系统调用：a7 是号，参数 a0 … a5，结果在 a0
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm("ecall", .{
        .out = .{ "={a0}", isize },
        .in = .{ .{ "{a7}", n }, .{ "{a0}", a }, .{ "{a1}", b }, .{ "{a2}", c }, .{ "{a3}", d }, .{ "{a4}", e }, .{ "{a5}", f } },
        .clobber = .{"memory"},
    });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第一种布局、TCB 在线程指针（tp）下面：块就从 tp 起（lld 的 getTlsTpOffset 是 0），16 字节的 TCB 在 tp 前面，Thread 存在 tp - 8
pub const tls_above: bool = true;
pub const tcb_size: usize = 16;
pub const tp_offset: usize = 0;
pub const thread_slot: isize = -8;

pub fn set_thread_pointer(tp: usize) void {
    #asm("mv tp, {0}", .{ .in = .{.{ "r", tp }}, .clobber = .{"memory"} });
}

pub fn thread_pointer() usize {
    return #asm("mv {0}, tp", .{ .out = .{ "=r", usize } });
}

// ---------------------------------------------------------------- 线程
// 参数次序同 aarch64：flags、stack、ptid、tls、ctid。子线程清 s0（帧指针）和 ra、跳到 entry(arg)，不回来
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\ecall
        \\bnez a0, 1f
        \\li s0, 0
        \\li ra, 0
        \\mv a0, a5
        \\jr a6
        \\1:
        , .{
            .out = .{ "={a0}", isize },
            .in = .{ .{ "{a7}", Sys.clone as usize }, .{ "{a0}", flags }, .{ "{a1}", stack }, .{ "{a2}", ptid }, .{ "{a3}", tls }, .{ "{a4}", ctid }, .{ "{a5}", arg }, .{ "{a6}", entry } },
            .clobber = .{"memory"},
        });
}

pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\li a7, 215
        \\ecall
        \\li a0, 0
        \\li a7, 93
        \\ecall
        \\unimp
        , .{ .in = .{ .{ "{a0}", at }, .{ "{a1}", len } }, .clobber = .{ "a7", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口：先设 gp（链接器松弛成按 gp 寻址的要它；设的这条本身不能松弛），清 s0、ra（调用栈到这里为止），sp 指着 argc
@naked
export fn _start() noreturn {
    #asm(
        \\.option push
        \\.option norelax
        \\lla gp, __global_pointer$
        \\.option pop
        \\li s0, 0
        \\li ra, 0
        \\mv a0, sp
        \\call bs_linux_start
        \\unimp
    );
}

// 不带 SA_RESTORER：内核让处理函数返回到 vDSO 的 __vdso_rt_sigreturn（同 musl）
pub fn restorer_addr() usize {
    return 0;
}

pub const o_directory: i32 = 0x10000;

pub const vdso_clock_gettime: []const u8 = "__vdso_clock_gettime";

// ---------------------------------------------------------------- 栈回溯（unwind.bsl 顺着帧指针链走）
// s0 指着这一帧的顶上（进来时的 sp）：返回地址在 s0 - 8，上一帧的 s0 在 s0 - 16
pub const fp_link: i64 = -16;
pub const fp_ra: i64 = -8;

// 同 arch.aarch64.bsl：入口写成裸的，进来时的 ra、s0 是调用方的
@naked
export fn _Unwind_Backtrace(callback: ?*anyopaque, data: ?*anyopaque) void { // C 的原型返回 i32：本体放进 a0
    #asm(
        \\mv a2, s0
        \\mv a3, ra
        \\tail bs_fp_backtrace
    );
}

// ---------------------------------------------------------------- memcpy 这几个
// 这个模块的函数带 "no-builtins"（运行时的模块）：循环不会被换成调它们自己

export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    for i in [0..n) { dst[i] = src[i]; }
    return dst;
}

export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    if (#int_from_ptr(dst) <= #int_from_ptr(src)) {
        for i in [0..n) { dst[i] = src[i]; }
    } else {
        var i = n;
        while (i > 0) {
            i -= 1;
            dst[i] = src[i];
        }
    }
    return dst;
}

export fn memset(dst: [*]u8, byte: i32, n: usize) [*]u8 {
    const b = #trunc(u8, byte);
    for i in [0..n) { dst[i] = b; }
    return dst;
}
