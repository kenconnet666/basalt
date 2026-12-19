//! 内核接口里各架构不一样的常数和结构，32 位 ARM（EABI）的：同 abi.bsl。常数同通用的；信号集、k_sigaction 按 32 位的字，
//! 带 64 位偏移、时间的系统调用换成 32 位的写法（_llseek、mmap2、偶数寄存器对齐的 pread64、statx、clock_nanosleep_time64），
//! std 在 32 位上调的 time64 的名字（__clock_gettime64 这些，同 musl）也在这里转给 crt 的。参考 musl 的 arch/arm/、src/stat/fstatat.c

import .arch.{raw6};
import .syscalls.{Sys};

pub const map_anonymous: usize = 0x20;
pub const sigchld: usize = 17;
pub const sig_block: usize = 0; // rt_sigprocmask 的 how
pub const sig_unblock: usize = 1;
pub const sig_setmask: usize = 2;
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

pub fn kernel_action(handler: usize, flags: u32, restorer: usize, mask: SigSet) KernelAction {
    return .{ .handler, .flags = flags, .restorer, .mask };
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

// stat：32 位上用 statx（时间是 64 位的），转成 std 要的布局（musl 的 32 位 ARM：mode 在 16、size 在 48、mtime 在 120，共 152 字节）
pub fn fstatat(fd: usize, path: usize, st: usize, flags: usize) isize {
    var x: [32]u64 = undefined; // struct statx（256 字节，8 字节对齐）
    const r = raw6(Sys.statx as usize, fd, path, flags, 0x7ff, #int_from_ptr(&x), 0); // STATX_BASIC_STATS
    if (r < 0) return r;
    const out: [*]u8 = #ptr_from_int([*]u8, st);
    for i in [0..152) { out[i] = 0; }
    const b = #int_from_ptr(&x);
    #ptr_from_int(*u32, st + 16).* = #ptr_from_int(*const u16, b + 28).* as u32; // stx_mode
    #ptr_from_int(*u64, st + 48).* = #ptr_from_int(*const u64, b + 40).*; // stx_size
    #ptr_from_int(*i64, st + 120).* = #ptr_from_int(*const i64, b + 112).*; // stx_mtime
    #ptr_from_int(*u32, st + 128).* = #ptr_from_int(*const u32, b + 120).*;
    return r;
}

pub fn lseek(fd: usize, off: i64, whence: usize) i64 {
    var result: i64 = 0;
    const r = raw6(Sys.llseek as usize, fd, hi(off), lo(off), #int_from_ptr(&result), whence, 0);
    return if (r < 0) r as i64 else result;
}

// EABI：64 位的参数放在偶数号起的一对寄存器里，中间空一个（r3）
pub fn pread(fd: usize, buf: usize, n: usize, off: i64) isize {
    return raw6(Sys.pread64 as usize, fd, buf, n, 0, lo(off), hi(off));
}

pub fn pwrite(fd: usize, buf: usize, n: usize, off: i64) isize {
    return raw6(Sys.pwrite64 as usize, fd, buf, n, 0, lo(off), hi(off));
}

// mmap2 的偏移按 4096 字节的页
pub fn mmap(addr: usize, len: usize, prot: usize, flags: usize, fd: usize, off: i64) isize {
    if (off & 4095 != 0) return -22; // EINVAL
    return raw6(Sys.mmap2 as usize, addr, len, prot, flags, fd, #trunc(usize, #bit_cast(u64, off) >> 12));
}

pub fn nanosleep(req: usize, rem: usize) isize {
    return raw6(Sys.clock_nanosleep_time64 as usize, 0, 0, req, rem, 0, 0); // CLOCK_REALTIME、相对时间
}

// ---------------------------------------------------------------- std 在 32 位上调的 time64 的名字（同 musl）：转给 crt 的

extern fn clock_gettime(id: i32, ts: *[2]i64) i32;
extern fn time(out: ?*i64) i64;
extern fn localtime_r(t: *const i64, tm: *anyopaque) ?*anyopaque;
@link_name("nanosleep") extern fn nanosleep_c(req: *const [2]i64, rem: ?*anyopaque) i32; // 名字同上面的 pub fn
extern fn utimensat(fd: i32, path: [*:0]const u8, times: ?*const anyopaque, flags: i32) i32;
@link_name("fstatat") extern fn fstatat_c(fd: i32, path: [*:0]const u8, st: *anyopaque, flags: i32) i32;

export fn __clock_gettime64(id: i32, ts: *[2]i64) i32 {
    return clock_gettime(id, ts);
}

export fn __time64(out: ?*i64) i64 {
    return time(out);
}

export fn __localtime64_r(t: *const i64, tm: *anyopaque) ?*anyopaque {
    return localtime_r(t, tm);
}

export fn __nanosleep_time64(req: *const [2]i64, rem: ?*anyopaque) i32 {
    return nanosleep_c(req, rem);
}

export fn __utimensat_time64(fd: i32, path: [*:0]const u8, times: ?*const anyopaque, flags: i32) i32 {
    return utimensat(fd, path, times, flags);
}

export fn __fstatat_time64(fd: i32, path: [*:0]const u8, st: *anyopaque, flags: i32) i32 {
    return fstatat_c(fd, path, st, flags);
}
