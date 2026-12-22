//! 不链 C 库的 Linux 程序里和架构有关的（i686，i386 的 ABI）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/i386/（pthread_arch.h、
//! crt_arch.h）、src/thread/i386/（clone.s、__set_thread_area.s、__unmapself.s）、src/signal/i386/restore.s；系统调用号在
//! syscalls.i686.bsl，32 位的系统调用的差别（_llseek、mmap2、time64、statx）在 abi.i686.bsl。

import .syscalls.{Sys};

// 系统调用：int $0x80，eax 是号，参数 ebx ecx edx esi edi ebp。ebp 是帧指针、ebx 在 PIC 里是 GOT 的指针：都不能直接当约束，
// 七个数放在数组里、汇编里先存下 ebp / ebx 再逐个装（eax 最后装：数组的地址在它里面）
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    const args = [7]usize{ n, a, b, c, d, e, f };
    return #asm(
        \\pushl %ebp
        \\pushl %ebx
        \\movl 4(%eax), %ebx
        \\movl 8(%eax), %ecx
        \\movl 12(%eax), %edx
        \\movl 16(%eax), %esi
        \\movl 20(%eax), %edi
        \\movl 24(%eax), %ebp
        \\movl (%eax), %eax
        \\int $0x80
        \\popl %ebx
        \\popl %ebp
        ,
        .{
            .out = .{ "={eax}", isize },
            .in = .{.{ "{eax}", &args }},
            .clobber = .{ "ecx", "edx", "esi", "edi", "memory" }
        });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第二种布局（同 x86_64）：块在线程指针下面、末尾就是它；%gs:0 存它自己（LLVM 取线程局部变量的地址时读），%gs:4 是 Thread。
// %gs 是 GDT 里的一项：第一次 set_thread_area 让内核挑一项（entry_number 给 -1），记下来，选择子是 项 · 8 + 3
pub const tls_above: bool = false;
pub const tcb_size: usize = 32;
pub const tp_offset: usize = 0; // 第一种布局才用
pub const tp_bias: usize = 0;
pub const thread_slot: isize = 4; // Thread 存在 tp 加多少

// struct user_desc：entry_number、base_addr、limit、标志（seg_32bit、limit_in_pages、useable：0x51）
var gdt_entry: u32 = 0xffffffff;

pub fn set_thread_pointer(tp: usize) void {
    var desc = [4]u32{ gdt_entry, tp, 0xfffff, 0x51 };
    if (raw6(Sys.set_thread_area as usize, #int_from_ptr(&desc), 0, 0, 0, 0, 0) != 0) return;
    gdt_entry = desc[0];
    const selector: u16 = #trunc(u16, desc[0] * 8 + 3);
    #asm("movw {0}, %gs", .{ .in = .{.{ "r", selector }}, .clobber = .{"memory"} });
}

pub fn thread_pointer() usize {
    return #asm("movl %gs:0, {0}", .{ .out = .{ "=r", usize } });
}

// ---------------------------------------------------------------- 线程
// 参数次序：flags、stack、ptid、tls、ctid（i386 的 tls 是 struct user_desc 的地址：同一项 GDT、新的基址）。arg 放在新栈的顶上，
// entry 放 ebp（子线程里还在）；子线程清 ebp（栈回溯到这里为止）、call entry（它从 4(%esp) 读到 arg），不回来
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    var desc = [4]u32{ gdt_entry, tls, 0xfffff, 0x51 };
    const top = (stack & ~(15 as usize)) - 16;
    #ptr_from_int(*usize, top).* = arg;
    const args = [7]usize{ Sys.clone as usize, flags, top, ptid, #int_from_ptr(&desc), ctid, entry };
    return #asm(
        \\pushl %ebp
        \\pushl %ebx
        \\movl 4(%eax), %ebx
        \\movl 8(%eax), %ecx
        \\movl 12(%eax), %edx
        \\movl 16(%eax), %esi
        \\movl 20(%eax), %edi
        \\movl 24(%eax), %ebp
        \\movl (%eax), %eax
        \\int $0x80
        \\testl %eax, %eax
        \\jnz 1f
        \\movl %ebp, %eax
        \\xorl %ebp, %ebp
        \\calll *%eax
        \\hlt
        \\1:
        \\popl %ebx
        \\popl %ebp
        ,
        .{
            .out = .{ "={eax}", isize },
            .in = .{.{ "{eax}", &args }},
            .clobber = .{ "ecx", "edx", "esi", "edi", "memory" }
        });
}

// 分离的线程结束：放掉自己的映射（栈也在里面）再结束，中间不能再碰栈（ebx 不回来了，可以直接用）
pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\movl %edx, %ebx
        \\movl $91, %eax
        \\int $0x80
        \\xorl %ebx, %ebx
        \\movl $1, %eax
        \\int $0x80
        \\hlt
        , .{ .in = .{ .{ "{edx}", at }, .{ "{ecx}", len } }, .clobber = .{ "eax", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口（同 musl 的 crt_arch.h）：清 ebp（调用栈到这里为止），esp 对齐 16，把进来时的 esp（指着 argc）压栈当参数调 bs_linux_start
@naked
export fn _start() noreturn {
    #asm(
        \\xorl %ebp, %ebp
        \\movl %esp, %eax
        \\andl $-16, %esp
        \\subl $12, %esp
        \\pushl %eax
        \\calll bs_linux_start
        \\hlt
    );
}

// 信号处理函数返回到这里（sigaction 带 SA_RESTORER）：调 rt_sigreturn
pub fn restorer_addr() usize {
    const f: *fn () void = restore_rt;
    return #int_from_ptr(f);
}

@naked
fn restore_rt() void {
    #asm(
        \\movl $173, %eax
        \\int $0x80
        \\hlt
    );
}

pub const o_directory: i32 = 0x10000;

pub const vdso_clock_gettime: []const u8 = "__vdso_clock_gettime64"; // 32 位的程序要 64 位时间的那个

// ---------------------------------------------------------------- 栈回溯（unwind.bsl 顺着帧指针链走）
// push %ebp; mov %esp, %ebp：上一帧的 ebp 在 ebp、返回地址在 ebp + 4
pub const fp_link: isize = 0;
pub const fp_ra: isize = 4;

// 入口写成裸的：参数在栈上（callback 在 4(%esp)、data 在 8(%esp)），进来时的 ebp 是调用方的、(%esp) 是回到它的地址；
// 按 cdecl 压四个参数调 bs_fp_backtrace(callback, data, 调用方的 ebp, 返回地址)
@naked
export fn _Unwind_Backtrace(callback: ?*anyopaque, data: ?*anyopaque) void { // C 的原型返回 i32：本体放进 eax
    #asm(
        \\movl (%esp), %eax
        \\pushl %eax
        \\pushl %ebp
        \\pushl 16(%esp)
        \\pushl 16(%esp)
        \\calll bs_fp_backtrace
        \\addl $16, %esp
        \\retl
    );
}
