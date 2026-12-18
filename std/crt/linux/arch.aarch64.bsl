//! 不链 C 库的 Linux 程序里和架构有关的（aarch64）：同 arch.x86_64.bsl 的那几样。参考 musl 的 arch/aarch64/、
//! src/thread/aarch64/（clone.s、__unmapself.s）、src/signal/aarch64/。

pub const Sys = enum(usize) {
    getcwd = 17,
    eventfd2 = 19,
    dup3 = 24,
    fcntl = 25,
    inotify_init1 = 26,
    inotify_add_watch = 27,
    ioctl = 29,
    flock = 32,
    mkdirat = 34,
    unlinkat = 35,
    renameat = 38,
    chdir = 49,
    openat = 56,
    close = 57,
    pipe2 = 59,
    getdents64 = 61,
    lseek = 62,
    read = 63,
    write = 64,
    pread64 = 67,
    pwrite64 = 68,
    ppoll = 73,
    readlinkat = 78,
    newfstatat = 79,
    utimensat = 88,
    personality = 92,
    exit = 93,
    exit_group = 94,
    set_tid_address = 96,
    futex = 98,
    nanosleep = 101,
    clock_gettime = 113,
    ptrace = 117,
    sched_getaffinity = 123,
    sched_yield = 124,
    kill = 129,
    tgkill = 131,
    sigaltstack = 132,
    rt_sigaction = 134,
    rt_sigprocmask = 135,
    setpgid = 154,
    prctl = 167,
    getpid = 172,
    gettid = 178,
    socket = 198,
    socketpair = 199,
    bind = 200,
    listen = 201,
    accept = 202,
    connect = 203,
    getsockname = 204,
    sendto = 206,
    recvfrom = 207,
    setsockopt = 208,
    munmap = 215,
    clone = 220,
    execve = 221,
    mmap = 222,
    mprotect = 226,
    madvise = 233,
    accept4 = 242,
    wait4 = 260,
    getrandom = 278,
};

// 系统调用：x8 是号，参数 x0 … x5，结果在 x0
pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm("svc #0", .{
        .out = .{ "={x0}", isize },
        .in = .{ .{ "{x8}", n }, .{ "{x0}", a }, .{ "{x1}", b }, .{ "{x2}", c }, .{ "{x3}", d }, .{ "{x4}", e }, .{ "{x5}", f } },
        .clobber = .{"memory"},
    });
}

// ---------------------------------------------------------------- 线程指针、TLS
// TLS 的第一种布局：线程指针（tpidr_el0）指着 16 字节的 TCB（第一格是 dtv，静态的程序不用；第二格放 Thread），
// 块从 tp + align_up(16, 对齐) 起（同 lld 的 getTlsTpOffset）
pub const tls_above: bool = true;
pub const tcb_size: usize = 16;

pub fn set_thread_pointer(tp: usize) void {
    #asm("msr tpidr_el0, {0}", .{ .in = .{.{ "r", tp }}, .clobber = .{"memory"} });
}

pub fn thread_pointer() usize {
    return #asm("mrs {0}, tpidr_el0", .{ .out = .{ "=r", usize } });
}

// ---------------------------------------------------------------- 线程
// 系统调用的参数次序和 x86_64 不同：flags、stack、ptid、tls、ctid。子线程清帧指针和返回地址（栈回溯到这里为止）、跳到 entry(arg)，不回来
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\svc #0
        \\cbnz x0, 1f
        \\mov x29, #0
        \\mov x30, #0
        \\mov x0, x9
        \\br x10
        \\1:
        , .{
            .out = .{ "={x0}", isize },
            .in = .{ .{ "{x8}", Sys.clone as usize }, .{ "{x0}", flags }, .{ "{x1}", stack }, .{ "{x2}", ptid }, .{ "{x3}", tls }, .{ "{x4}", ctid }, .{ "{x9}", arg }, .{ "{x10}", entry } },
            .clobber = .{"memory"},
        });
}

pub fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\mov x8, #215
        \\svc #0
        \\mov x0, #0
        \\mov x8, #93
        \\svc #0
        \\brk #0
        , .{ .in = .{ .{ "{x0}", at }, .{ "{x1}", len } }, .clobber = .{ "x8", "memory" } });
    unreachable;
}

// ---------------------------------------------------------------- 入口、信号返回

// 进程入口：sp 指着 argc（内核给的已经对齐 16）；清帧指针和返回地址（调用栈到这里为止）
@naked
export fn _start() noreturn {
    #asm(
        \\mov x29, #0
        \\mov x30, #0
        \\mov x0, sp
        \\bl bs_linux_start
        \\brk #0
    );
}

// 不带 SA_RESTORER：内核让处理函数返回到 vDSO 的 __kernel_rt_sigreturn（同 musl）
pub fn restorer_addr() usize {
    return 0;
}

pub const o_directory: i32 = 0x4000;

pub const vdso_clock_gettime: []const u8 = "__kernel_clock_gettime";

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
