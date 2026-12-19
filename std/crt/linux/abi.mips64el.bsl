//! 内核接口里各架构不一样的常数和结构，MIPS（N64）的：同 abi.bsl。参考 musl 的 arch/mips64/bits/、ksigaction.h、kstat.h

import .arch.{raw6};
import .syscalls.{Sys};

pub const map_anonymous: usize = 0x800;
pub const sigchld: usize = 18;
pub const sig_block: usize = 1; // rt_sigprocmask 的 how
pub const sig_unblock: usize = 2;
pub const sig_setmask: usize = 3;
pub const sock_dgram: usize = 1; // MIPS 上 SOCK_STREAM 是 2、SOCK_DGRAM 是 1
pub const tcgets: usize = 0x540d;

// 内核的信号集：128 个信号、16 字节
pub const SigSet = [2]u64;
pub const sigset_bytes: usize = 16;
pub const sigset_all: SigSet = .{ ~(0 as u64), ~(0 as u64) };

pub fn sigset_one(sig: i32) SigSet {
    var s: SigSet = .{ 0, 0 };
    const i = (sig - 1) as usize;
    s[i / 64] = (1 as u64) << ((i % 64) as u6);
    return s;
}

// glibc 的 sigset_t（128 字节）↔ 内核的（前 16 个字节）
pub fn sigset_in(m: *const [16]u64) SigSet {
    return .{ m[0], m[1] };
}

pub fn sigset_out(k: SigSet, m: *[16]u64) void {
    for i in [0..16) { m[i] = 0; }
    m[0] = k[0];
    m[1] = k[1];
}

// 内核的 struct k_sigaction：flags（4 字节）在前、handler、掩码，最后一个指针不用（MIPS 没有 SA_RESTORER：处理函数返回到内核给的蹦床）
pub const KernelAction = struct { flags: u32 = 0, handler: usize = 0, mask: SigSet = .{ 0, 0 }, restorer: usize = 0 };

pub fn kernel_action(handler: usize, flags: u32, restorer: usize, mask: SigSet) KernelAction {
    _ = restorer;
    return .{ .flags, .handler, .mask };
}

pub fn action_flags(k: KernelAction) u32 {
    return k.flags;
}

// stat：内核的 struct stat（kstat）和 std 要的（glibc 的 stat64：mode 在 32、size 在 80、mtime 在 104，共 216 字节）不一样，
// 时间还是 32 位的秒：先读到内核的，再挪过去（std 只看这三样）
const Kstat = struct {
    dev: u32,
    pad1: [3]i32,
    ino: u64,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    rdev: u32,
    pad2: [3]i32,
    size: i64,
    atime: i32,
    atime_ns: i32,
    mtime: i32,
    mtime_ns: i32,
    ctime: i32,
    ctime_ns: i32,
    blksize: u32,
    pad3: u32,
    blocks: i64,
};

pub fn fstatat(fd: usize, path: usize, st: usize, flags: usize) isize {
    var k: Kstat = undefined;
    const r = raw6(Sys.newfstatat as usize, fd, path, #int_from_ptr(&k), flags, 0, 0);
    if (r < 0) return r;
    const out: [*]u8 = #ptr_from_int([*]u8, st);
    for i in [0..216) { out[i] = 0; }
    #ptr_from_int(*u32, st + 32).* = k.mode;
    #ptr_from_int(*i64, st + 80).* = k.size;
    #ptr_from_int(*i64, st + 104).* = k.mtime as i64;
    #ptr_from_int(*i64, st + 112).* = k.mtime_ns as i64;
    return r;
}
