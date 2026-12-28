//! 内核接口里各架构不一样的常数和结构，i686（i386）的：同 abi.bsl、和 abi.armv7.bsl 几乎一样（常数同通用的；信号集、k_sigaction 按 32 位的字），
//! 带 64 位偏移、时间的系统调用换成 32 位的写法（_llseek、mmap2、pread64 的偏移拆成两个字、statx、clock_nanosleep_time64），
//! std 在 32 位上调的 time64 的名字（__clock_gettime64 这些）在 time.bsl、file.bsl。参考 musl 的 arch/i386/、src/stat/fstatat.c

import .arch.{raw6};
import .syscalls.{Sys};

pub const map_anonymous: usize = 0x20;
pub const sigchld: usize = 17;
pub const sig_block: usize = 0; // rt_sigprocmask 的 how
pub const sig_unblock: usize = 1;
pub const sig_setmask: usize = 2;
// open 的 O_LARGEFILE：32 位的进程不带它时文件过了 2 GiB 读写报 EFBIG（glibc 的 open64、musl 的 open 都自动加）；i386 的值
pub const o_largefile: i32 = 0x8000;
pub const sock_dgram: usize = 2;
pub const tcgets: usize = 0x5401;

// 内核的信号集：64 个信号、两个 32 位的字
pub const SigSet = [2]u32;
pub const sigset_bytes: usize = 8;
pub const sigset_all: SigSet = .{ ~(0 as u32), ~(0 as u32) };

pub fn sigset_one(sig: i32) SigSet {
    var s: SigSet = .{ 0, 0 };
    const i = (sig - 1) as usize;
    s[i / 32] = (1 as u32) << ((i % 32) as u5);
    return s;
}

// std 给的 sigset_t（128 字节，按字）↔ 内核的（前 8 个字节）
pub const LibcSigset = [32]u32;

pub fn sigset_in(m: *const LibcSigset) SigSet {
    return .{ m[0], m[1] };
}

pub fn sigset_out(k: SigSet, m: *LibcSigset) void {
    for i in [0..32) { m[i] = 0; }
    m[0] = k[0];
    m[1] = k[1];
}

// 内核的 struct k_sigaction：handler、flags（unsigned long）、restorer、掩码，都按 4 字节
pub const KernelAction = struct { handler: usize = 0, flags: usize = 0, restorer: usize = 0, mask: SigSet = .{ 0, 0 } };

// 处理函数返回到哪要看有没有 SA_SIGINFO：带的，内核摆的是 rt 信号帧，走 rt_sigreturn（restorer）；不带的是老式的帧，只能走 sigreturn
// （同 glibc 的 restore / restore_rt）——走错了寄存器全从错的位置取，返回就崩
pub fn kernel_action(handler: usize, flags: u32, restorer: usize, mask: SigSet) KernelAction {
    const old_frame: *fn () void = restore;
    return .{
        .handler,
        .flags = flags,
        .restorer = if (flags & sa_siginfo != 0) restorer else #int_from_ptr(old_frame),
        .mask
    };
}

const sa_siginfo: u32 = 4;

@naked
fn restore() void {
    #asm(
        \\popl %eax
        \\movl $119, %eax
        \\int $0x80
        \\hlt
    );
}

pub fn action_flags(k: KernelAction) u32 {
    return k.flags;
}

// 64 位的数拆成低、高两个字
fn lo(x: i64) usize {
    return #trunc(u32, #bit_cast(u64, x));
}

fn hi(x: i64) usize {
    return #trunc(u32, #bit_cast(u64, x) >> 32);
}

// stat：32 位上用 statx（时间是 64 位的），转成 std 要的布局（musl 的 i386：mode 在 16、size 在 44、mtime 在 112，共 144 字节）
pub fn fstatat(fd: usize, path: usize, st: usize, flags: usize) isize {
    var x: [32]u64 = undefined; // struct statx（256 字节，8 字节对齐）
    const r = raw6(Sys.statx as usize, fd, path, flags, 0x7ff, #int_from_ptr(&x), 0); // STATX_BASIC_STATS
    if (r < 0) return r;
    const out: [*]u8 = #ptr_from_int([*]u8, st);
    for i in [0..144) { out[i] = 0; }
    const b = #int_from_ptr(&x);
    #ptr_from_int(*u32, st + 16).* = #ptr_from_int(*const u16, b + 28).* as u32; // stx_mode
    #ptr_from_int(*u64, st + 44).* = #ptr_from_int(*const u64, b + 40).*; // stx_size
    #ptr_from_int(*i64, st + 112).* = #ptr_from_int(*const i64, b + 112).*; // stx_mtime
    #ptr_from_int(*u32, st + 120).* = #ptr_from_int(*const u32, b + 120).*;
    return r;
}

pub fn lseek(fd: usize, off: i64, whence: usize) i64 {
    var result: i64 = 0;
    const r = raw6(Sys.llseek as usize, fd, hi(off), lo(off), #int_from_ptr(&result), whence, 0);
    return if (r < 0) r as i64 else result;
}

// 64 位的偏移拆成低、高两个参数（i386 不要求对齐）
pub fn pread(fd: usize, buf: usize, n: usize, off: i64) isize {
    return raw6(Sys.pread64 as usize, fd, buf, n, lo(off), hi(off), 0);
}

pub fn pwrite(fd: usize, buf: usize, n: usize, off: i64) isize {
    return raw6(Sys.pwrite64 as usize, fd, buf, n, lo(off), hi(off), 0);
}

pub fn ftruncate(fd: usize, n: i64) isize {
    return raw6(Sys.ftruncate as usize, fd, lo(n), hi(n), 0, 0, 0);
}

// mmap2 的偏移按 4096 字节的页
pub fn mmap(addr: usize, len: usize, prot: usize, flags: usize, fd: usize, off: i64) isize {
    if (off & 4095 != 0) return -22; // EINVAL
    return raw6(Sys.mmap2 as usize, addr, len, prot, flags, fd, #trunc(usize, #bit_cast(u64, off) >> 12));
}

pub fn nanosleep(req: usize, rem: usize) isize {
    return raw6(Sys.clock_nanosleep_time64 as usize, 0, 0, req, rem, 0, 0); // CLOCK_REALTIME、相对时间
}
