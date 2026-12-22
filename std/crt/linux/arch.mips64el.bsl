//! 不链 C 库的 Linux 程序里和架构有关的（mips64el，N64）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/mips64/（syscall_arch.h、
//! pthread_arch.h、crt_arch.h）、src/thread/mips64/（clone.s、__unmapself.s）；系统调用号在 syscalls.mips64el.bsl（从 5000 起），
//! 常数和结构里 MIPS 不一样的在 abi.mips64el.bsl。代码都是 PIC（abicalls）：函数进来按 $25 算 $gp，调用都经 $25。
//! 内联汇编按 reorder 编（LLVM 包的）：分支的延迟槽由汇编器填 nop。

// 系统调用：$2 是号，参数 $4 … $9，结果在 $2；出错时 $7 是非 0、$2 是正的 errno（这里取负，同别的架构）。
// $1 … $15、$24、$25、hi、lo 都会被改：参数先放在别的寄存器里，汇编里再挪过去
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm(
        \\move $2, {1}
        \\move $4, {2}
        \\move $5, {3}
        \\move $6, {4}
        \\move $7, {5}
        \\move $8, {6}
        \\move $9, {7}
        \\syscall
        \\beqz $7, 1f
        \\dsubu $2, $0, $2
        \\1:
        \\move {0}, $2
        , .{
            .out = .{ "=r", isize },
            .in = .{ .{ "r", n }, .{ "r", a }, .{ "r", b }, .{ "r", c }, .{ "r", d }, .{ "r", e }, .{ "r", f } },
            .clobber = .{
                "$1", "$2", "$3", "$4", "$5", "$6", "$7", "$8", "$9", "$10", "$11", "$12", "$13", "$14", "$15", "$24",
                "$25", "hi", "lo", "memory"
            },
        });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第一种布局（同 powerpc64le）：线程指针指着块的开头再往后 0x7000（lld 的 getTlsTpOffset），16 字节的 TCB 在块前面，Thread 存在
// 块的开头前 8 个字节。线程指针由内核记着（set_thread_area），读它用 rdhwr $29（老的内核、qemu 里模拟）
pub const tls_above: bool = true;
pub const tcb_size: usize = 16;
pub const tp_offset: usize = 0;
pub const tp_bias: usize = 0x7000;
pub const thread_slot: isize = -0x7008;

pub fn set_thread_pointer(tp: usize) void {
    _ = raw6(5242, tp, 0, 0, 0, 0, 0); // set_thread_area
}

pub fn thread_pointer() usize {
    return #asm(
        \\.set push
        \\.set mips64r2
        \\rdhwr $3, $29
        \\.set pop
        \\move {0}, $3
        , .{ .out = .{ "=r", usize }, .clobber = .{"$3"} });
}

// ---------------------------------------------------------------- 线程
// 参数次序：flags、stack、ptid、tls、ctid（同 musl 的 clone.s）。arg、entry 先放进 $16、$17（子线程里还在），子线程清 $fp、$ra，
// 经 $25 跳到 entry(arg)（不回来；返回地址是 0：栈回溯到这里为止，不然按 clone 的 CFI 去算子线程的栈）
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\move $4, {1}
        \\move $5, {2}
        \\move $6, {3}
        \\move $7, {5}
        \\move $8, {4}
        \\move $16, {6}
        \\move $17, {7}
        \\li $2, 5055
        \\syscall
        \\beqz $7, 1f
        \\dsubu $2, $0, $2
        \\b 2f
        \\1:
        \\bnez $2, 2f
        \\move $30, $0
        \\move $4, $16
        \\move $25, $17
        \\move $31, $0
        \\jr $25
        \\teq $0, $0
        \\2:
        \\move {0}, $2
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
                "$1", "$2", "$3", "$4", "$5", "$6", "$7", "$8", "$9", "$10", "$11", "$12", "$13", "$14", "$15", "$16",
                "$17", "$24", "$25", "$31", "hi", "lo", "memory"
            },
        });
}

pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\li $2, 5011
        \\syscall
        \\li $4, 0
        \\li $2, 5058
        \\syscall
        \\teq $0, $0
        , .{ .in = .{ .{ "{$4}", at }, .{ "{$5}", len } }, .clobber = .{ "$2", "$7", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口（同 musl 的 crt_arch.h）：$gp 还没有，按 bal 拿到的地址和紧跟着的 .gpdword（这个标号相对 $gp 的偏移）算出来；
// 清 $fp（调用栈到这里为止），$4 给 bs_linux_start 进来时的 sp（指着 argc），sp 按 16 对齐，经 GOT 取它的地址放 $25 调它
// （.gpdword 写别的目标文件里的全局符号时 lld 算出的是 0 - gp：只给本地标号用）。MIPS 上链接器默认的入口叫 __start：两个名字都给
@naked
export fn _start() noreturn {
    #asm(
        \\.globl __start
        \\__start:
        \\.set push
        \\.set noreorder
        \\.p2align 3
        \\bal 1f
        \\move $fp, $0
        \\2:
        \\.gpdword 2b
        \\1:
        \\ld $gp, 0($ra)
        \\dsubu $gp, $ra, $gp
        \\move $4, $sp
        \\ld $25, %call16(bs_linux_start)($gp)
        \\and $sp, $sp, -16
        \\jalr $25
        \\nop
        \\teq $0, $0
        \\.set pop
    );
}

// MIPS 没有 SA_RESTORER：处理函数返回到内核给的蹦床（同 musl）
pub fn restorer_addr() usize {
    return 0;
}

pub const o_directory: i32 = 0x10000;

pub const vdso_clock_gettime: []const u8 = "__vdso_clock_gettime";

// 栈回溯按 .eh_frame 算（unwind.mips64el.bsl），不走帧指针链：这两个不用
pub const fp_link: isize = 0;
pub const fp_ra: isize = 0;
