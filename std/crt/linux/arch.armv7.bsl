//! 不链 C 库的 Linux 程序里和架构有关的（armv7，EABI 硬浮点，ARM 状态）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/arm/
//! （pthread_arch.h、crt_arch.h）、src/thread/arm/（clone.s、__unmapself.s）；系统调用号在 syscalls.armv7.bsl，32 位的系统调用的差别
//! （_llseek、mmap2、time64、statx）在 abi.armv7.bsl。

// 系统调用：r7 是号，参数 r0 … r5，结果在 r0
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm("svc #0", .{
        .out = .{ "={r0}", isize },
        .in = .{
            .{ "{r7}", n },
            .{ "{r0}", a },
            .{ "{r1}", b },
            .{ "{r2}", c },
            .{ "{r3}", d },
            .{ "{r4}", e },
            .{ "{r5}", f }
        },
        .clobber = .{"memory"},
    });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第一种布局（同 aarch64，TCB 是 8 字节）：线程指针（TPIDRURO，内核按 set_tls 设）指着 TCB（第一格是 dtv，静态的程序不用；
// 第二格放 Thread），块在 tp + 8 以后（lld 的 getTlsTpOffset）
pub const tls_above: bool = true;
pub const tcb_size: usize = 8;
pub const tp_offset: usize = 8;
pub const tp_bias: usize = 0;
pub const thread_slot: isize = 4;

pub fn set_thread_pointer(tp: usize) void {
    _ = raw6(0x0f0005, tp, 0, 0, 0, 0, 0); // ARM 私有的 set_tls
}

pub fn thread_pointer() usize {
    return #asm("mrc p15, 0, {0}, c13, c0, 3", .{ .out = .{ "=r", usize } });
}

// LLVM 在 ARM 上取 TLS 的地址时调它（RTABI：只能改 r0，别的寄存器、条件码都保持）
@naked
export fn __aeabi_read_tp() void {
    #asm(
        \\mrc p15, 0, r0, c13, c0, 3
        \\bx lr
    );
}

// ---------------------------------------------------------------- 线程
// 参数次序：flags、stack、ptid、tls、ctid（同 musl 的 clone.s）。寄存器不够七个参数用：放在数组里、汇编里逐个装（r0 最后装：
// 数组的地址可能就在 r0）。子线程清 fp、lr，跳到 entry(arg)（不回来；返回地址是 0：栈回溯到这里为止）
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    const args = [7]usize{ flags, stack, ptid, tls, ctid, arg, entry };
    return #asm(
        \\ldr r1, [{1}, #4]
        \\ldr r2, [{1}, #8]
        \\ldr r3, [{1}, #12]
        \\ldr r4, [{1}, #16]
        \\ldr r5, [{1}, #20]
        \\ldr r6, [{1}, #24]
        \\ldr r0, [{1}]
        \\mov r7, #120
        \\svc #0
        \\cmp r0, #0
        \\bne 1f
        \\mov fp, #0
        \\mov lr, #0
        \\mov r0, r5
        \\bx r6
        \\1:
        , .{
            .out = .{ "={r0}", isize },
            .in = .{.{ "r", &args }},
            .clobber = .{ "r1", "r2", "r3", "r4", "r5", "r6", "r7", "lr", "memory" },
        });
}

pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\mov r7, #91
        \\svc #0
        \\mov r0, #0
        \\mov r7, #1
        \\svc #0
        \\bkpt #0
        , .{ .in = .{ .{ "{r0}", at }, .{ "{r1}", len } }, .clobber = .{ "r7", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口（同 musl 的 crt_arch.h）：清 fp、lr（调用栈到这里为止），r0 给 bs_linux_start 进来时的 sp（指着 argc），sp 按 16 对齐
@naked
export fn _start() noreturn {
    #asm(
        \\mov fp, #0
        \\mov lr, #0
        \\mov r0, sp
        \\bic r1, r0, #15
        \\mov sp, r1
        \\bl bs_linux_start
        \\bkpt #0
    );
}

// 不带 SA_RESTORER：内核让处理函数返回到它给的 sigpage 里的 sigreturn（同 musl 不设时）
pub fn restorer_addr() usize {
    return 0;
}

pub const o_directory: i32 = 0x4000; // ARM 的和通用的（0x10000）不一样

pub const vdso_clock_gettime: []const u8 = "__vdso_clock_gettime64"; // 32 位的程序要 64 位时间的那个

// ---------------------------------------------------------------- 栈回溯（unwind.bsl 顺着帧指针链走）
// ARM 状态下 LLVM 的帧：push {r11, lr}、r11 指着存下来的 r11——上一帧的 fp 在 fp、返回地址在 fp + 4
pub const fp_link: isize = 0;
pub const fp_ra: isize = 4;

// 同 arch.aarch64.bsl：入口写成裸的，进来时的 fp、lr 是调用方的
@naked
export fn _Unwind_Backtrace(callback: ?*anyopaque, data: ?*anyopaque) void { // C 的原型返回 i32：本体放进 r0
    #asm(
        \\mov r2, fp
        \\mov r3, lr
        \\b bs_fp_backtrace
    );
}

// ARM EHABI 取寄存器（std.diag.runtime.frames 在 ARM 上用它拿 r15）：只有 PC——unwind.bsl 的 Context 第一格
export fn _Unwind_VRS_Get(ctx: *const usize, class: i32, reg: u32, rep: i32, value: *usize) i32 {
    if (class != 0 or reg != 15 or rep != 0) return 2; // _UVRSR_FAILED
    value.* = ctx.*;
    return 0;
}
