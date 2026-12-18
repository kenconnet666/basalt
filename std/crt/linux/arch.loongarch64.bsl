//! 不链 C 库的 Linux 程序里和架构有关的（loongarch64）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/loongarch64/、
//! src/thread/loongarch64/（clone.s、__unmapself.s）；系统调用号是通用的那套（syscalls.bsl）。

import .syscalls.{Sys};

// 系统调用：a7 是号，参数 a0 … a5，结果在 a0；t0 … t8 被改（同 musl 的 syscall_arch.h）。约束里的寄存器写正式的名字
// （$r4 是 a0、$r11 是 a7、$r12 … $r20 是 t0 … t8：LLVM 不认 ABI 的别名）
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm("syscall 0", .{
        .out = .{ "={$r4}", isize },
        .in = .{ .{ "{$r11}", n }, .{ "{$r4}", a }, .{ "{$r5}", b }, .{ "{$r6}", c }, .{ "{$r7}", d }, .{ "{$r8}", e }, .{ "{$r9}", f } },
        .clobber = .{ "$r12", "$r13", "$r14", "$r15", "$r16", "$r17", "$r18", "$r19", "$r20", "memory" },
    });
}

// ---------------------------------------------------------------- 线程指针、TLS
// 同 riscv64：块从线程指针（$tp）起（lld 的 getTlsTpOffset 是 0），16 字节的 TCB 在 tp 前面，Thread 存在 tp - 8
pub const tls_above: bool = true;
pub const tcb_size: usize = 16;
pub const tp_offset: usize = 0;
pub const thread_slot: isize = -8;

pub fn set_thread_pointer(tp: usize) void {
    #asm("move $tp, {0}", .{ .in = .{.{ "r", tp }}, .clobber = .{"memory"} });
}

pub fn thread_pointer() usize {
    return #asm("move {0}, $tp", .{ .out = .{ "=r", usize } });
}

// ---------------------------------------------------------------- 线程
// 参数次序是内核默认的那种（loongarch64 不选 CLONE_BACKWARDS，和 aarch64、riscv64 不同）：flags、stack、ptid、ctid、tls。
// 子线程清 $fp 和 $ra、跳到 entry(arg)，不回来
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\syscall 0
        \\bnez $a0, 1f
        \\move $fp, $zero
        \\move $ra, $zero
        \\move $a0, $a5
        \\jirl $zero, $a6, 0
        \\1:
        , .{
            .out = .{ "={$r4}", isize },
            .in = .{ .{ "{$r11}", Sys.clone as usize }, .{ "{$r4}", flags }, .{ "{$r5}", stack }, .{ "{$r6}", ptid }, .{ "{$r7}", ctid }, .{ "{$r8}", tls }, .{ "{$r9}", arg }, .{ "{$r10}", entry } },
            .clobber = .{ "$r12", "$r13", "$r14", "$r15", "$r16", "$r17", "$r18", "$r19", "$r20", "memory" },
        });
}

pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\li.d $a7, 215
        \\syscall 0
        \\move $a0, $zero
        \\li.d $a7, 93
        \\syscall 0
        \\break 0
        , .{ .in = .{ .{ "{$r4}", at }, .{ "{$r5}", len } }, .clobber = .{ "$r11", "$r12", "$r13", "$r14", "$r15", "$r16", "$r17", "$r18", "$r19", "$r20", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口：清 $fp、$ra（调用栈到这里为止），$sp 指着 argc
@naked
export fn _start() noreturn {
    #asm(
        \\move $fp, $zero
        \\move $ra, $zero
        \\move $a0, $sp
        \\bl bs_linux_start
        \\break 0
    );
}

// 不带 SA_RESTORER：内核让处理函数返回到 vDSO 的 __vdso_rt_sigreturn（同 musl）
pub fn restorer_addr() usize {
    return 0;
}

pub const o_directory: i32 = 0x10000;

pub const vdso_clock_gettime: []const u8 = "__vdso_clock_gettime";

// ---------------------------------------------------------------- 栈回溯（unwind.bsl 顺着帧指针链走）
// $fp 指着这一帧的顶上（进来时的 $sp）：返回地址在 fp - 8，上一帧的 $fp 在 fp - 16
pub const fp_link: i64 = -16;
pub const fp_ra: i64 = -8;

// 同 arch.aarch64.bsl：入口写成裸的，进来时的 $ra、$fp 是调用方的
@naked
export fn _Unwind_Backtrace(callback: ?*anyopaque, data: ?*anyopaque) void { // C 的原型返回 i32：本体放进 $a0
    #asm(
        \\move $a2, $fp
        \\move $a3, $ra
        \\b bs_fp_backtrace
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
