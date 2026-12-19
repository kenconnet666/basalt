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
pub const sock_dgram: usize = 2;
pub const tcgets: usize = if (builtin.arch == "powerpc64le") 0x402c7413 else 0x5401; // PowerPC 的 ioctl 号带方向和大小

// 内核的信号集：64 个信号、8 字节
pub const SigSet = u64;
pub const sigset_bytes: usize = 8;
pub const sigset_all: SigSet = ~(0 as u64);

pub fn sigset_one(sig: i32) SigSet {
    return (1 as u64) << ((sig - 1) as u6);
}

// glibc 的 sigset_t（128 字节）↔ 内核的（前 8 个字节）
pub fn sigset_in(m: *const [16]u64) SigSet {
    return m[0];
}

pub fn sigset_out(k: SigSet, m: *[16]u64) void {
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
