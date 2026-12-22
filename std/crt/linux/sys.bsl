//! 不链 C 库的 Linux 程序（std/crt/start/start.linux.bsl）的底层：系统调用、errno、线程局部变量的块。
//! 这个文件夹是 basalt 写的一个小 C 库：导出 std 用到的 C 函数，语义照 C 库（出错返回 -1、设 errno），结构的布局照 glibc 的
//! （std.sys.posix 按 builtin.libc 挑名字和布局，不链 C 库时是 "none"、按 glibc 的那支走）。只在这样的构建里读进来（load.Program.nocrt）。
//! 和架构有关的（系统调用号、线程指针、TLS 的布局、clone、入口）在 arch.<架构>.bsl：x86_64、aarch64。参考 musl 的 src/、arch/。

// ---------------------------------------------------------------- 系统调用（号在 syscalls.bsl，陷入在 arch.<架构>.bsl）

pub import .syscalls.{Sys};
pub import .arch.{raw6};
import .arch;
import .abi;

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
// 有符号的整数参数（fd、标志）：按字长的补码（32 位上 i64 先收成 isize）
pub fn s(x: i64) usize {
    return #bit_cast(usize, x as isize);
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

// C 的 syscall(n, ...)：可变参数在 x86_64、aarch64 的 Linux 上和定长的一样放在寄存器
export fn syscall(n: isize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return check(raw6(#bit_cast(usize, n), a, b, c, d, e, f));
}

// 结束整个进程（不跑 atexit）
pub fn exit_now(code: i32) noreturn {
    while (true) _ = raw(.exit_group, #bit_cast(u32, code), 0, 0);
}

pub fn map(len: usize) ?usize {
    const r = abi.mmap(0, len, 3, 2 | abi.map_anonymous, s(-1), 0); // 读写、私有（2）、匿名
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

// ---------------------------------------------------------------- 线程局部变量
// 程序的 PT_TLS 是模板：每个线程一块 [模板的初值 filesz 字节，余下清零]。块和线程指针（tp）怎么摆按架构（arch.tls_above）：
// x86_64 是第二种布局（块在 tp 下面，tp 存它自己），aarch64、riscv64 是第一种（块在 tp + align_up(tp_offset, 对齐) 起；
// tp_offset 是 0 的 TCB 放在 tp 前面）；这个线程的 Thread 存在 tp + arch.thread_slot（thread.bsl）。偏移同 lld 算的

// ELF 的程序头：64 位的和 32 位的字段次序不一样（flags 的位置）
pub const Phdr = if (#size_of(usize) == 4) Phdr32 else Phdr64;
const Phdr64 = struct {
    kind: u32,
    flags: u32,
    offset: u64,
    vaddr: u64,
    paddr: u64,
    filesz: u64,
    memsz: u64,
    alignment: u64
};
const Phdr32 = struct {
    kind: u32,
    offset: u32,
    vaddr: u32,
    paddr: u32,
    filesz: u32,
    memsz: u32,
    flags: u32,
    alignment: u32
};
pub const pt_tls: u32 = 7;
pub const pt_phdr: u32 = 6;
pub const pt_gnu_eh_frame: u32 = 0x6474e550;

var tls_image: usize = 0; // 模板的地址（加上装载偏移）
var tls_filesz: usize = 0;
var tls_memsz: usize = 0;
var tls_align: usize = 1; // PT_TLS 的 p_align：偏移按它算（同 lld 的 getTlsTpOffset），块本身至少按 16 对齐

// 程序自己的程序头（dl_iterate_phdr、找 .eh_frame 用）
pub var phdrs: usize = 0;
pub var phdr_count: usize = 0;
pub var load_bias: usize = 0;

// .eh_frame_hdr 运行时的地址（PT_GNU_EH_FRAME；链接时带 --eh-frame-hdr），没有是 0：按 .eh_frame 展开的架构用（unwind.x86_64.bsl 这些）
pub fn eh_frame_hdr() usize {
    const ph: [*]const Phdr = #ptr_from_int([*]const Phdr, phdrs);
    for i in [0..phdr_count) {
        if (ph[i].kind == pt_gnu_eh_frame) return load_bias + ph[i].vaddr as usize;
    }
    return 0;
}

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
    arch.set_thread_pointer(tls_place(at));
}

pub fn align_up(x: usize, a: usize) usize {
    return (x + a - 1) & ~(a - 1);
}

// 一个线程的 TLS 块要多少字节（含对齐的余量和 TCB）
pub fn tls_bytes() usize {
    return block_align() + align_up(tls_memsz, tls_align) + align_up(arch.tcb_size, tls_align) + arch.tcb_size;
}

// 在 at 开始的 tls_bytes() 字节里（清过零的）摆好一个线程的块：返回线程指针
pub fn tls_place(at: usize) usize {
    if (arch.tls_above) {
        const base = align_up(at + arch.tcb_size, block_align()); // 前面留出 TCB（tp_offset 是 0 时它在块前面）
        copy_image(base + align_up(arch.tp_offset, tls_align));
        return base + arch.tp_bias;
    }
    const block = align_up(at, block_align());
    copy_image(block);
    const tp = block + align_up(tls_memsz, tls_align);
    #ptr_from_int(*usize, tp).* = tp;
    return tp;
}

fn copy_image(block: usize) void {
    if (tls_image == 0) return;
    const dst: [*]u8 = #ptr_from_int([*]u8, block);
    const src: [*]const u8 = #ptr_from_int([*]const u8, tls_image);
    for i in [0..tls_filesz) {
        dst[i] = src[i];
    }
}

fn block_align() usize {
    return #max(tls_align, 16);
}

pub fn thread_pointer() usize {
    return arch.thread_pointer();
}
