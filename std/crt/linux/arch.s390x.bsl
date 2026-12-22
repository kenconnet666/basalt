//! 不链 C 库的 Linux 程序里和架构有关的（s390x，大端）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/s390x/、
//! src/thread/s390x/（clone.s、__unmapself.s）、crt_arch.h；系统调用号在 syscalls.s390x.bsl。

import .syscalls.{Sys};

// 系统调用：svc 0，r1 是号，参数 r2 … r7，结果在 r2（别的寄存器不变）。mmap 的六个参数要放在内存里、传它们的地址（同 musl 的 __syscall6）
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    if (n == Sys.mmap as usize) {
        var args = [6]usize{ a, b, c, d, e, f };
        return svc(n, #int_from_ptr(&args), 0, 0, 0, 0, 0);
    }
    return svc(n, a, b, c, d, e, f);
}

fn svc(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm("svc 0", .{
        .out = .{ "={r2}", isize },
        .in = .{
            .{ "{r1}", n },
            .{ "{r2}", a },
            .{ "{r3}", b },
            .{ "{r4}", c },
            .{ "{r5}", d },
            .{ "{r6}", e },
            .{ "{r7}", f }
        },
        .clobber = .{"memory"},
    });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第二种布局（同 x86_64）：块在线程指针下面、末尾就是它；线程指针放在访问寄存器 a0（高 32 位）、a1（低 32 位）里。
// TCB 64 字节（tp:0 存它自己、tp:8 是 Thread、栈保护的 tp:0x28 也在里面）
pub const tls_above: bool = false;
pub const tcb_size: usize = 64;
pub const tp_offset: usize = 0; // 第一种布局才用
pub const tp_bias: usize = 0;
pub const thread_slot: isize = 8;

pub fn set_thread_pointer(tp: usize) void {
    #asm(
        \\sar %a1, {0}
        \\srlg %r0, {0}, 32
        \\sar %a0, %r0
        , .{ .in = .{.{ "r", tp }}, .clobber = .{ "r0", "memory" } });
}

pub fn thread_pointer() usize {
    return #asm(
        \\ear {0}, %a0
        \\sllg {0}, {0}, 32
        \\ear {0}, %a1
        , .{ .out = .{ "=&r", usize } });
}

// ---------------------------------------------------------------- 线程
// 参数次序：stack、flags、ptid、ctid、tls（CLONE_BACKWARDS2）。子线程在新栈上留出 160 字节的保存区、back chain 写 0（栈回溯到这里为止），
// 调 entry(arg)，不回来；arg、entry 放在 r8、r9（内核把寄存器原样给子线程）
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\svc 0
        \\ltgr %r2, %r2
        \\jnz 1f
        \\aghi %r15, -160
        \\xc 0(8,%r15), 0(%r15)
        \\lgr %r2, %r8
        \\basr %r14, %r9
        \\j .
        \\1:
        , .{
            .out = .{ "={r2}", isize },
            .in = .{
                .{ "{r1}", Sys.clone as usize },
                .{ "{r2}", stack & ~(7 as usize) },
                .{ "{r3}", flags },
                .{ "{r4}", ptid },
                .{ "{r5}", ctid },
                .{ "{r6}", tls },
                .{ "{r8}", arg },
                .{ "{r9}", entry }
            },
            .clobber = .{ "r14", "cc", "memory" },
        });
}

pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\svc 91
        \\lghi %r2, 0
        \\svc 1
        \\j .
        , .{ .in = .{ .{ "{r2}", at }, .{ "{r3}", len } }, .clobber = .{"memory"} });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口：r15 指着 argc；留出 160 字节的保存区、back chain 写 0（调用栈到这里为止）
@naked
export fn _start() noreturn {
    #asm(
        \\lgr %r2, %r15
        \\aghi %r15, -160
        \\lghi %r0, 0
        \\stg %r0, 0(%r15)
        \\brasl %r14, bs_linux_start
        \\j .
    );
}

// 不带 SA_RESTORER：内核让处理函数返回到 vDSO 的 sigreturn（同 musl）
pub fn restorer_addr() usize {
    return 0;
}

pub const o_directory: i32 = 0x10000;

pub const vdso_clock_gettime: []const u8 = "__kernel_clock_gettime";

// ---------------------------------------------------------------- 栈回溯（unwind.bsl 顺着 back chain 走：函数都带 "backchain"）
// 每一帧的 0(r15) 是上一帧的 r15；一个函数存的 r14（返回地址）在它调用方的帧的 112（保存区里 r14 那格）
pub const fp_link: isize = 0;
pub const fp_ra: isize = 112;

// 入口写成裸的：进来时 r14 是回到调用方的地址，0(r15) 是调用方的调用方的帧
@naked
export fn _Unwind_Backtrace(callback: ?*anyopaque, data: ?*anyopaque) void { // C 的原型返回 i32：本体放进 r2
    #asm(
        \\lg %r4, 0(%r15)
        \\lgr %r5, %r14
        \\jg bs_fp_backtrace
    );
}
