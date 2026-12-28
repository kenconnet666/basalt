//! 内核接口里各架构不一样的常数和结构（不链 C 库的 Linux 程序用）：这份是通用的（x86_64、aarch64、riscv64、loongarch64、powerpc64le、
//! s390x），MIPS 的在 abi.mips64el.bsl（mmap、信号的号和信号集、k_sigaction、stat 都不一样）。参考 musl 的 arch/<架构>/bits/、
//! ksigaction.h、kstat.h。只跟架构有关、和指令无关的放这里；系统调用的陷入、TLS、入口在 arch.<架构>.bsl

import builtin;
import .arch.{raw6};
import .syscalls.{Sys};

pub const map_anonymous: usize = 0x20;
pub const sigchld: usize = 17;
pub const sig_block: usize = 0; // rt_sigprocmask 的 how
pub const sig_unblock: usize = 1;
pub const sig_setmask: usize = 2;
// open 的 O_LARGEFILE：32 位的进程不带它时文件过了 2 GiB 读写报 EFBIG（glibc 的 open64、musl 的 open 都自动加）；64 位的内核对 64 位的进程本来就不限
pub const o_largefile: i32 = 0;
pub const sock_dgram: usize = 2;
pub const tcgets: usize = if (builtin.arch == "powerpc64le") 0x402c7413 else 0x5401; // PowerPC 的 ioctl 号带方向和大小

// 内核的信号集：64 个信号、8 字节
pub const SigSet = u64;
pub const sigset_bytes: usize = 8;
pub const sigset_all: SigSet = ~(0 as u64);

pub fn sigset_one(sig: i32) SigSet {
    return (1 as u64) << ((sig - 1) as u6);
}

// std 给的 sigset_t（glibc / musl 的：128 字节，按字）↔ 内核的（前 8 个字节）
pub const LibcSigset = [128 / #size_of(usize)]usize;

pub fn sigset_in(m: *const LibcSigset) SigSet {
    return m[0];
}

pub fn sigset_out(k: SigSet, m: *LibcSigset) void {
    for i in [0..16) { m[i] = 0; }
    m[0] = k;
}

// 内核的 struct k_sigaction：handler、flags、restorer、掩码
pub const KernelAction = struct { handler: usize = 0, flags: u64 = 0, restorer: usize = 0, mask: SigSet = 0 };

pub fn kernel_action(handler: usize, flags: u32, restorer: usize, mask: SigSet) KernelAction {
    return .{ .handler, .flags = flags as u64, .restorer, .mask };
}

pub fn action_flags(k: KernelAction) u32 {
    return #trunc(u32, k.flags);
}

// stat：这些架构上内核的 struct stat 就是 std（glibc 的布局）要的，直接写进调用方的
pub fn fstatat(fd: usize, path: usize, st: usize, flags: usize) isize {
    return raw6(Sys.newfstatat as usize, fd, path, st, flags, 0, 0);
}

// 带 64 位偏移、时间的系统调用：64 位的架构上直接调（32 位的拆成两个字、换成 time64 的：abi.armv7.bsl）。结果同 raw6（负的是 -errno）
pub fn lseek(fd: usize, off: i64, whence: usize) i64 {
    return raw6(Sys.lseek as usize, fd, #bit_cast(usize, off), whence, 0, 0, 0) as i64;
}

pub fn pread(fd: usize, buf: usize, n: usize, off: i64) isize {
    return raw6(Sys.pread64 as usize, fd, buf, n, #bit_cast(usize, off), 0, 0);
}

pub fn pwrite(fd: usize, buf: usize, n: usize, off: i64) isize {
    return raw6(Sys.pwrite64 as usize, fd, buf, n, #bit_cast(usize, off), 0, 0);
}

pub fn ftruncate(fd: usize, n: i64) isize {
    return raw6(Sys.ftruncate as usize, fd, #bit_cast(usize, n), 0, 0, 0, 0);
}

pub fn mmap(addr: usize, len: usize, prot: usize, flags: usize, fd: usize, off: i64) isize {
    return raw6(Sys.mmap as usize, addr, len, prot, flags, fd, #bit_cast(usize, off));
}

// req、rem：两个 i64 的 timespec
pub fn nanosleep(req: usize, rem: usize) isize {
    return raw6(Sys.nanosleep as usize, req, rem, 0, 0, 0, 0);
}
