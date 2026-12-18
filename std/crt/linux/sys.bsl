//! 不链 C 库的 Linux 程序（std/crt/crt.linux.bsl）的底层：系统调用、errno、线程局部变量的块。
//! 这个文件夹是 basalt 写的一个小 C 库：导出 std 用到的 C 函数，语义照 C 库（出错返回 -1、设 errno），结构的布局照 glibc 的
//! （std.sys.posix 按 builtin.libc 挑名字和布局，不链 C 库时是 "none"、按 glibc 的那支走）。只在这样的构建里读进来（load.Program.nocrt）。
//! 现在只有 x86_64（别的架构的系统调用号、TLS 布局以后在 CI 上加）。参考 musl 的 src/ 和 arch/x86_64/。

// ---------------------------------------------------------------- 系统调用（x86_64：rax 是号，参数 rdi rsi rdx r10 r8 r9；rcx、r11 被改）

pub const Sys = enum(usize) {
    read = 0,
    write = 1,
    open = 2,
    close = 3,
    poll = 7,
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
    dup2 = 33,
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
    mkdir = 83,
    rmdir = 84,
    unlink = 87,
    readlink = 89,
    ptrace = 101,
    setpgid = 109,
    sigaltstack = 131,
    personality = 135,
    prctl = 157,
    arch_prctl = 158,
    gettid = 186,
    time = 201,
    futex = 202,
    sched_getaffinity = 204,
    getdents64 = 217,
    set_tid_address = 218,
    clock_gettime = 228,
    exit_group = 231,
    tgkill = 234,
    inotify_add_watch = 254,
    openat = 257,
    newfstatat = 262,
    renameat = 264,
    utimensat = 280,
    accept4 = 288,
    eventfd2 = 290,
    pipe2 = 293,
    inotify_init1 = 294,
    getrandom = 318,
};

pub fn raw6(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return #asm("syscall", .{
        .out = .{ "={rax}", isize },
        .in = .{ .{ "{rax}", n }, .{ "{rdi}", a }, .{ "{rsi}", b }, .{ "{rdx}", c }, .{ "{r10}", d }, .{ "{r8}", e }, .{ "{r9}", f } },
        .clobber = .{ "rcx", "r11", "memory" },
    });
}

// 不设 errno 的（返回 -errno）
pub fn raw(n: Sys, a: usize, b: usize, c: usize) isize {
    return raw6(n as usize, a, b, c, 0, 0, 0);
}

// 照 C 库：出错返回 -1、设 errno
pub fn call(n: Sys, a: usize, b: usize, c: usize) isize {
    return check(raw6(n as usize, a, b, c, 0, 0, 0));
}

pub fn call6(n: Sys, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return check(raw6(n as usize, a, b, c, d, e, f));
}

// 常见的参数：有符号的、指针
pub fn s(x: i64) usize {
    return #bit_cast(usize, x);
}

pub fn p(x: ?*const anyopaque) usize {
    return if (x) |q| #int_from_ptr(q) else 0;
}

// 内核返回 -4095 … -1 是出错（-errno）：照 C 库换成 -1、设 errno
pub fn check(r: isize) isize {
    if (r < 0 and r > -4096) {
        errno_value = (-r) as i32;
        return -1;
    }
    return r;
}

// 返回 i32 的那些（文件描述符、0 / -1）：r 是 call 已经换好的（再 check 一遍会把 -1 当成 EPERM）
pub fn int(r: isize) i32 {
    return #trunc(i32, r);
}

pub fn failed(r: isize) bool {
    return r < 0 and r > -4096;
}

threadlocal var errno_value: i32 = 0;

pub fn set_errno(e: i32) void {
    errno_value = e;
}

pub fn get_errno() i32 {
    return errno_value;
}

export fn __errno_location() *i32 {
    return &errno_value;
}

// C 的 syscall(n, ...)：可变参数在 x86_64 上和定长的一样放在寄存器、第 7 个起放栈上
export fn syscall(n: isize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return check(raw6(#bit_cast(usize, n), a, b, c, d, e, f));
}

// 结束整个进程（不跑 atexit）
pub fn exit_now(code: i32) noreturn {
    while (true) _ = raw(.exit_group, #bit_cast(u32, code), 0, 0);
}

pub fn map(len: usize) ?usize {
    const r = raw6(Sys.mmap as usize, 0, len, 3, 0x22, s(-1), 0); // 读写、私有匿名
    return if (failed(r)) null else #bit_cast(usize, r);
}

pub fn unmap(at: usize, len: usize) void {
    _ = raw(.munmap, at, len, 0);
}

// ---------------------------------------------------------------- 等一个地址（futex）

pub fn futex_wait(addr: *const u32, expect: u32) void {
    _ = raw6(Sys.futex as usize, #int_from_ptr(addr), 128, expect, 0, 0, 0); // FUTEX_WAIT_PRIVATE
}

pub fn futex_wake(addr: *const u32, n: u32) void {
    _ = raw6(Sys.futex as usize, #int_from_ptr(addr), 129, n, 0, 0, 0); // FUTEX_WAKE_PRIVATE
}

// 小锁：没抢到就在 futex 上等（同 musl 的 __lock：0 空、1 有人拿着、2 有人在等）
pub const Lock = struct {
    state: u32 = 0,

    pub fn lock(self: *Lock) void {
        if (#atomic_cmpxchg(&self.state, 0, 1, .acquire, .relaxed) == null) return;
        while (#atomic_rmw(&self.state, .xchg, 2, .acquire) != 0) futex_wait(&self.state, 2);
    }

    pub fn unlock(self: *Lock) void {
        if (#atomic_rmw(&self.state, .xchg, 0, .release) == 2) futex_wake(&self.state, 1);
    }
};

// ---------------------------------------------------------------- 线程局部变量（x86_64 是 TLS 的第二种布局）
// 程序的 PT_TLS 是模板：每个线程一块，块的末尾就是线程指针（fs），fs:0 存它自己（LLVM 取线程局部变量的地址时读），
// fs:8 是这个线程的 Thread（thread.bsl）。块里是 [模板的初值 filesz 字节，余下清零]，从 tp - align_up(memsz, align) 开始
// （同 lld 算的偏移）

pub const Phdr = struct { kind: u32, flags: u32, offset: u64, vaddr: u64, paddr: u64, filesz: u64, memsz: u64, alignment: u64 };
pub const pt_tls: u32 = 7;
pub const pt_phdr: u32 = 6;
pub const pt_gnu_eh_frame: u32 = 0x6474e550;
const tcb_size: usize = 64; // fs:0 自己、fs:8 线程；栈保护的 fs:0x28 也落在这里面

var tls_image: usize = 0; // 模板的地址（加上装载偏移）
var tls_filesz: usize = 0;
var tls_memsz: usize = 0;
var tls_align: usize = 1; // PT_TLS 的 p_align：偏移按它算（同 lld 的 getTlsTpOffset），块本身至少按 16 对齐

// 程序自己的程序头（dl_iterate_phdr、找 .eh_frame 用）
pub var phdrs: usize = 0;
pub var phdr_count: usize = 0;
pub var load_bias: usize = 0;

pub fn tls_init(phdr: usize, phnum: usize) void {
    phdrs = phdr;
    phdr_count = phnum;
    const ph: [*]const Phdr = #ptr_from_int([*]const Phdr, phdr);
    for i in [0..phnum) {
        if (ph[i].kind == pt_phdr) load_bias = phdr -% ph[i].vaddr;
    }
    for i in [0..phnum) {
        if (ph[i].kind != pt_tls) continue;
        tls_image = load_bias +% ph[i].vaddr;
        tls_filesz = ph[i].filesz;
        tls_memsz = ph[i].memsz;
        tls_align = #max(1, ph[i].alignment as usize);
    }
    const at = map(tls_bytes()) ?? exit_now(127);
    set_thread_pointer(tls_place(at));
}

pub fn set_thread_pointer(tp: usize) void {
    _ = raw(.arch_prctl, 0x1002, tp, 0); // ARCH_SET_FS
}

pub fn align_up(x: usize, a: usize) usize {
    return (x + a - 1) & ~(a - 1);
}

// 一个线程的 TLS 块要多少字节（含对齐的余量和 TCB）
pub fn tls_bytes() usize {
    return block_align() + align_up(tls_memsz, tls_align) + tcb_size;
}

// 在 at 开始的 tls_bytes() 字节里（清过零的）摆好一个线程的块：返回线程指针
pub fn tls_place(at: usize) usize {
    const block = align_up(at, block_align());
    const dst: [*]u8 = #ptr_from_int([*]u8, block);
    if (tls_image != 0) {
        const src: [*]const u8 = #ptr_from_int([*]const u8, tls_image);
        for i in [0..tls_filesz) {
            dst[i] = src[i];
        }
    }
    const tp = block + align_up(tls_memsz, tls_align);
    #ptr_from_int(*usize, tp).* = tp;
    return tp;
}

fn block_align() usize {
    return #max(tls_align, 16);
}

pub fn thread_pointer() usize {
    return #asm("movq %fs:0, {0}", .{ .out = .{ "=r", usize } });
}
