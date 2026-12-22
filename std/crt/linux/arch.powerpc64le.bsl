//! 不链 C 库的 Linux 程序里和架构有关的（powerpc64le，ELFv2）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/powerpc64/、
//! src/thread/powerpc64/（clone.s、__unmapself.s）、crt_arch.h；系统调用号在 syscalls.powerpc64le.bsl。

// 系统调用：r0 是号，参数 r3 … r8，结果在 r3；出错时 CR0 的 SO 位置上、r3 是正的 errno（这里取负，同别的架构）。
// r0、r3 … r12 都会被改：参数先放在别的寄存器里，汇编里再挪过去
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm(
        \\mr 0, {1}
        \\mr 3, {2}
        \\mr 4, {3}
        \\mr 5, {4}
        \\mr 6, {5}
        \\mr 7, {6}
        \\mr 8, {7}
        \\sc
        \\bns+ 1f
        \\neg 3, 3
        \\1:
        \\mr {0}, 3
        , .{
            .out = .{ "=r", isize },
            .in = .{ .{ "r", n }, .{ "r", a }, .{ "r", b }, .{ "r", c }, .{ "r", d }, .{ "r", e }, .{ "r", f } },
            .clobber = .{
                "r0", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "r12", "cr0", "ctr", "xer", "memory"
            },
        });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第一种布局：线程指针 r13 指着块的开头再往后 0x7000（同 lld 的 getTlsTpOffset），16 字节的 TCB 在块前面，Thread 存在
// 块的开头前 8 个字节
pub const tls_above: bool = true;
pub const tcb_size: usize = 16;
pub const tp_offset: usize = 0;
pub const tp_bias: usize = 0x7000;
pub const thread_slot: isize = -0x7008;

pub fn set_thread_pointer(tp: usize) void {
    #asm("mr 13, {0}", .{ .in = .{.{ "r", tp }}, .clobber = .{"memory"} });
}

pub fn thread_pointer() usize {
    return #asm("mr {0}, 13", .{ .out = .{ "=r", usize } });
}

// ---------------------------------------------------------------- 线程
// 参数次序：flags、stack、ptid、tls、ctid（CLONE_BACKWARDS）。新栈上先压一个空的帧（back chain 是 0：栈回溯到这里为止）；
// 子线程经 ctr 调 entry(arg)，r12 放入口的地址（ELFv2 的全局入口按它算 TOC），不回来
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\mr 3, {1}
        \\mr 4, {2}
        \\mr 5, {3}
        \\mr 6, {5}
        \\mr 7, {4}
        \\mr 29, {6}
        \\mr 30, {7}
        \\clrrdi 4, 4, 4
        \\li 0, 0
        \\stdu 0, -32(4)
        \\li 0, 120
        \\sc
        \\bns+ 1f
        \\neg 3, 3
        \\1:
        \\cmpdi 3, 0
        \\bne 2f
        \\mr 3, 29
        \\mr 12, 30
        \\mtctr 30
        \\bctrl
        \\trap
        \\2:
        \\mr {0}, 3
        , .{
            .out = .{ "=r", isize },
            .in = .{
                .{ "r", flags },
                .{ "r", stack },
                .{ "r", ptid },
                .{ "r", ctid },
                .{ "r", tls },
                .{ "r", arg },
                .{ "r", entry }
            },
            .clobber = .{
                "r0", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "r12", "r29", "r30", "cr0", "ctr", "xer",
                "lr", "memory"
            },
        });
}

pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\li 0, 91
        \\sc
        \\li 3, 0
        \\li 0, 1
        \\sc
        \\trap
        , .{ .in = .{ .{ "{r3}", at }, .{ "{r4}", len } }, .clobber = .{ "r0", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口：内核给的 r12 是入口的地址，按它设 TOC（r2）；r1 指着 argc，对齐 16 后压一个空的帧（back chain 是 0）
@naked
export fn _start() noreturn {
    #asm(
        \\addis 2, 12, .TOC.-_start@ha
        \\addi 2, 2, .TOC.-_start@l
        \\mr 3, 1
        \\clrrdi 1, 1, 4
        \\li 0, 0
        \\stdu 0, -32(1)
        \\mtlr 0
        \\bl bs_linux_start
        \\nop
        \\trap
    );
}

// 没有 SA_RESTORER：内核让处理函数返回到 vDSO 的 sigtramp（同 musl）
pub fn restorer_addr() usize {
    return 0;
}

pub const o_directory: i32 = 0x4000; // PowerPC 的和通用的（0x10000）不一样

pub const vdso_clock_gettime: []const u8 = "__kernel_clock_gettime";

// ---------------------------------------------------------------- 栈回溯（unwind.bsl 顺着 back chain 走）
// 每一帧的 0(r1) 是上一帧的 r1；一个函数的返回地址存在它调用方的帧的 16(r1)
pub const fp_link: isize = 0;
pub const fp_ra: isize = 16;

// 入口写成裸的：进来时 lr 是回到调用方的地址，0(r1) 是调用方的调用方的帧（它的 16 处是再上一层的返回地址）
@naked
export fn _Unwind_Backtrace(callback: ?*anyopaque, data: ?*anyopaque) void { // C 的原型返回 i32：本体放进 r3
    #asm(
        \\ld 5, 0(1)
        \\mflr 6
        \\b bs_fp_backtrace
    );
}
