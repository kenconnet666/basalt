//! 不链 C 库的 Linux 程序里和架构有关的（x86_64）：系统调用号和陷入、线程指针、TLS 的布局、clone、进程入口、信号返回、
//! memcpy 这几个。别的架构各一份（arch.<架构>.bsl），pub 的声明一样。参考 musl 的 arch/x86_64/、src/thread/x86_64/。
//! 系统调用只列两边都有的（open、poll、dup2、mkdir 这些老的用 openat、ppoll、dup3、mkdirat 代替）

pub const Sys = enum(usize) {
    read = 0,
    write = 1,
    close = 3,
    lseek = 8,
    mmap = 9,
    mprotect = 10,
    munmap = 11,
    rt_sigaction = 13,
    rt_sigprocmask = 14,
    ioctl = 16,
    pread64 = 17,
    pwrite64 = 18,
    sched_yield = 24,
    madvise = 28,
    nanosleep = 35,
    getpid = 39,
    socket = 41,
    connect = 42,
    accept = 43,
    sendto = 44,
    recvfrom = 45,
    bind = 49,
    listen = 50,
    getsockname = 51,
    socketpair = 53,
    setsockopt = 54,
    clone = 56,
    execve = 59,
    exit = 60,
    wait4 = 61,
    kill = 62,
    fcntl = 72,
    flock = 73,
    getcwd = 79,
    chdir = 80,
    ptrace = 101,
    setpgid = 109,
    sigaltstack = 131,
    personality = 135,
    prctl = 157,
    gettid = 186,
    futex = 202,
    sched_getaffinity = 204,
    getdents64 = 217,
    set_tid_address = 218,
    clock_gettime = 228,
    exit_group = 231,
    tgkill = 234,
    inotify_add_watch = 254,
    openat = 257,
    mkdirat = 258,
    newfstatat = 262,
    unlinkat = 263,
    renameat = 264,
    readlinkat = 267,
    ppoll = 271,
    utimensat = 280,
    accept4 = 288,
    eventfd2 = 290,
    dup3 = 292,
    pipe2 = 293,
    inotify_init1 = 294,
    getrandom = 318,
};

// 系统调用：rax 是号，参数 rdi rsi rdx r10 r8 r9；rcx、r11 被改
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm("syscall", .{
        .out = .{ "={rax}", isize },
        .in = .{ .{ "{rax}", n }, .{ "{rdi}", a }, .{ "{rsi}", b }, .{ "{rdx}", c }, .{ "{r10}", d }, .{ "{r8}", e }, .{ "{r9}", f } },
        .clobber = .{ "rcx", "r11", "memory" },
    });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第二种布局：块在线程指针（fs）下面、末尾就是它；fs:0 存它自己（LLVM 取线程局部变量的地址时读），fs:8 是 Thread；
// TCB 64 字节（栈保护的 fs:0x28 也落在里面）
pub const tls_above: bool = false;
pub const tcb_size: usize = 64;

pub fn set_thread_pointer(tp: usize) void {
    _ = raw6(158, 0x1002, tp, 0, 0, 0, 0); // arch_prctl(ARCH_SET_FS)
}

pub fn thread_pointer() usize {
    return #asm("movq %fs:0, {0}", .{ .out = .{ "=r", usize } });
}

// ---------------------------------------------------------------- 线程
// clone 以后子线程在新栈上、还在这段汇编里：清 rbp、压一个 0 当返回地址再跳到 entry(arg)（栈回溯到这里为止：不会按父线程的帧接着往上算），
// 不回来。父线程拿到 tid 照常返回。系统调用的参数次序：flags、stack、ptid、ctid、tls
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\syscall
        \\testq %rax, %rax
        \\jnz 1f
        \\xorl %ebp, %ebp
        \\movq %r9, %rdi
        \\pushq $0
        \\jmpq *%r12
        \\1:
        , .{
            .out = .{ "={rax}", isize },
            .in = .{ .{ "{rax}", Sys.clone as usize }, .{ "{rdi}", flags }, .{ "{rsi}", stack }, .{ "{rdx}", ptid }, .{ "{r10}", ctid }, .{ "{r8}", tls }, .{ "{r9}", arg }, .{ "{r12}", entry } },
            .clobber = .{ "rcx", "r11", "memory" },
        });
}

// 分离的线程结束：放掉自己的映射（栈也在里面）再结束，中间不能再碰栈
pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\movl $11, %eax
        \\syscall
        \\xorl %edi, %edi
        \\movl $60, %eax
        \\syscall
        \\ud2
        , .{ .in = .{ .{ "{rdi}", at }, .{ "{rsi}", len } }, .clobber = .{ "rax", "rcx", "r11", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口：内核把 argc、argv、环境变量、辅助向量依次放在栈顶；rsp 对齐 16，调用前清 rbp（调用栈到这里为止）
@naked
export fn _start() noreturn {
    #asm(
        \\xorl %ebp, %ebp
        \\movq %rsp, %rdi
        \\andq $-16, %rsp
        \\callq bs_linux_start
        \\ud2
    );
}

// 信号处理函数返回到这里（sigaction 带 SA_RESTORER）：调 rt_sigreturn。栈回溯认它跨过信号帧（unwind.x86_64.bsl）
pub fn restorer_addr() usize {
    const f: *fn () void = restore_rt;
    return #int_from_ptr(f);
}

@naked
fn restore_rt() void {
    #asm(
        \\movq $15, %rax
        \\syscall
        \\ud2
    );
}

// open 的标志里各架构不一样的（别的同 x86_64：O_CLOEXEC、O_PATH、O_NONBLOCK……）
pub const o_directory: i32 = 0x10000;

// vDSO 里的 clock_gettime
pub const vdso_clock_gettime: []const u8 = "__vdso_clock_gettime";

// ---------------------------------------------------------------- memcpy 这几个
// System V 的调用约定：rdi、rsi、rdx，返回值在 rax。rep movsb / stosb：有 ERMS 的 CPU 上大块快，小块也过得去；
// LLVM 把定长的小拷贝自己展开，调到这里的多是变长的

@naked
export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) void { // C 的原型返回 dst：汇编把它放进 rax
    #asm(
        \\movq %rdi, %rax
        \\movq %rdx, %rcx
        \\rep movsb
        \\retq
    );
}

// 重叠时：目标在源的后面就从后往前拷（方向标志拷完复位）
@naked
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rdi, %rax
        \\movq %rdx, %rcx
        \\cmpq %rsi, %rdi
        \\jbe 1f
        \\leaq (%rsi,%rcx), %r8
        \\cmpq %r8, %rdi
        \\jae 1f
        \\leaq -1(%rsi,%rcx), %rsi
        \\leaq -1(%rdi,%rcx), %rdi
        \\std
        \\rep movsb
        \\cld
        \\retq
        \\1:
        \\rep movsb
        \\retq
    );
}

@naked
export fn memset(dst: [*]u8, byte: i32, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rdi, %r8
        \\movl %esi, %eax
        \\movq %rdx, %rcx
        \\rep stosb
        \\movq %r8, %rax
        \\retq
    );
}
