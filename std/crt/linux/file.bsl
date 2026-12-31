//*
文件、目录、描述符、内存映射：一个函数一个系统调用，照 C 库的返回值（出错 -1、设 errno）。
*//

import builtin;
import .sys.{call, call6, check, int, s, p};
import .abi;
import .mem.{malloc, free};
import .arch;

const at_fdcwd: i64 = -100;

pub export fn read(fd: i32, buf: [*]u8, n: usize) isize {
    return call(.read, s(fd), #int_from_ptr(buf), n);
}

export fn write(fd: i32, buf: [*]const u8, n: usize) isize {
    return call(.write, s(fd), #int_from_ptr(buf), n);
}

pub export fn close(fd: i32) i32 {
    return int(call(.close, s(fd), 0, 0));
}

// C 的 open(path, flags, ...)：模式是可变参数，在 x86_64、aarch64 的 Linux 上和第三个定长参数在同一个寄存器
pub export fn open(path: [*:0]const u8, flags: i32, mode: u32) i32 {
    return int(call6(.openat, s(at_fdcwd), #int_from_ptr(path), s(flags | abi.o_largefile), mode, 0, 0));
}

export fn openat(dir: i32, path: [*:0]const u8, flags: i32, mode: u32) i32 {
    return int(call6(.openat, s(dir), #int_from_ptr(path), s(flags | abi.o_largefile), mode, 0, 0));
}

// 偏移是 64 位的（32 位上拆成两个字：abi）
export fn lseek(fd: i32, off: i64, whence: i32) i64 {
    const r = abi.lseek(s(fd), off, s(whence));
    return if (r < 0) check(#trunc(isize, r)) as i64 else r;
}

export fn lseek64(fd: i32, off: i64, whence: i32) i64 {
    return lseek(fd, off, whence);
}

export fn pread(fd: i32, buf: [*]u8, n: usize, off: i64) isize {
    return check(abi.pread(s(fd), #int_from_ptr(buf), n, off));
}

export fn pread64(fd: i32, buf: [*]u8, n: usize, off: i64) isize {
    return pread(fd, buf, n, off);
}

export fn pwrite(fd: i32, data: [*]const u8, n: usize, off: i64) isize {
    return check(abi.pwrite(s(fd), #int_from_ptr(data), n, off));
}

export fn pwrite64(fd: i32, data: [*]const u8, n: usize, off: i64) isize {
    return pwrite(fd, data, n, off);
}

// 结构按 std 要的（glibc 的布局）：大多数架构上就是内核的 struct stat，MIPS 的转一下（abi.fstatat）
export fn fstatat(fd: i32, path: [*:0]const u8, st: *anyopaque, flags: i32) i32 {
    return int(check(abi.fstatat(s(fd), #int_from_ptr(path), #int_from_ptr(st), s(flags))));
}

export fn fstatat64(fd: i32, path: [*:0]const u8, st: *anyopaque, flags: i32) i32 {
    return fstatat(fd, path, st, flags);
}

export fn fstat(fd: i32, st: *anyopaque) i32 {
    return fstatat(fd, "", st, 0x1000); // AT_EMPTY_PATH
}

export fn stat(path: [*:0]const u8, st: *anyopaque) i32 {
    return fstatat(#trunc(i32, at_fdcwd), path, st, 0);
}

// 32 位的 std 按 musl 的 time64 名字调（结构本来就是 64 位时间的）；64 位上没人调
export fn __fstatat_time64(fd: i32, path: [*:0]const u8, st: *anyopaque, flags: i32) i32 {
    return fstatat(fd, path, st, flags);
}

export fn __utimensat_time64(fd: i32, path: [*:0]const u8, times: ?*const anyopaque, flags: i32) i32 {
    return utimensat(fd, path, times, flags);
}

export fn utimensat(fd: i32, path: [*:0]const u8, times: ?*const anyopaque, flags: i32) i32 {
    return int(call6(.utimensat, s(fd), #int_from_ptr(path), p(times), s(flags), 0, 0));
}

// 老的 unlink、rmdir、mkdir、readlink、dup2、poll 只有 x86_64 有：都用 *at、dup3、ppoll（各架构都有）；rename 用 renameat2
export fn unlink(path: [*:0]const u8) i32 {
    return int(call(.unlinkat, s(at_fdcwd), #int_from_ptr(path), 0));
}

export fn rmdir(path: [*:0]const u8) i32 {
    return int(call(.unlinkat, s(at_fdcwd), #int_from_ptr(path), 0x200)); // AT_REMOVEDIR
}

export fn mkdir(path: [*:0]const u8, mode: u32) i32 {
    return int(call(.mkdirat, s(at_fdcwd), #int_from_ptr(path), mode));
}

export fn rename(from: [*:0]const u8, to: [*:0]const u8) i32 {
    return int(call6(.renameat2, s(at_fdcwd), #int_from_ptr(from), s(at_fdcwd), #int_from_ptr(to), 0, 0)); // renameat 在 riscv64、loongarch64 上没有
}

export fn chdir(path: [*:0]const u8) i32 {
    return int(call(.chdir, #int_from_ptr(path), 0, 0));
}

// 内核返回的是长度（含结尾的 0）；C 库返回 buf
export fn getcwd(buf: [*]u8, size: usize) ?[*]u8 {
    if (call(.getcwd, #int_from_ptr(buf), size, 0) < 0) return null;
    return buf;
}

// 盘多大、还剩多少：内核的 struct statfs 换成 C 的 statvfs，只填前五项（都是 unsigned long：块、片多大，一共几片、空着几片、
// 不是 root 的能用几片）。内核的布局有三种：平常 64 位的一项八个字节；MIPS 的次序不同；s390x 和 32 位的头两项是四个字节
export fn statvfs(path: [*:0]const u8, out: [*]usize) i32 {
    var raw = #zero([32]u64);
    const at = #int_from_ptr(&raw);
    const r = if (comptime #size_of(usize) == 8) call(.statfs, #int_from_ptr(path), at, 0)
        else call(.statfs, #int_from_ptr(path), 84, at);
    if (r < 0) return -1;
    const half = #ptr_from_int([*]const u32, at);
    const short = comptime #size_of(usize) == 4 or builtin.arch == "s390x";
    const mips = comptime builtin.arch == "mips64el";
    const block = if (short) half[1] as u64 else raw[1];
    const piece = if (short) half[15] as u64 else if (mips) raw[2] else raw[9];
    const from: usize = if (short) 1 else if (mips) 3 else 2;
    out[0] = block as usize;
    out[1] = (if (piece == 0) block else piece) as usize;
    out[2] = raw[from] as usize;
    out[3] = raw[from + 1] as usize;
    out[4] = raw[if (mips) 7 else from + 2] as usize;
    return 0;
}

export fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize {
    return call6(.readlinkat, s(at_fdcwd), #int_from_ptr(path), #int_from_ptr(buf), size, 0, 0);
}

// 照 musl：按路径开一个 O_PATH 的描述符，读 /proc/self/fd/N 的链接（内核已经把 .、..、链接都解开了）。resolved 至少 4096 字节
export fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8 {
    const fd = open(path, 0x200000 | 0x80000, 0); // O_PATH | O_CLOEXEC
    if (fd < 0) return null;
    defer _ = close(fd);
    var link: [32]u8 = undefined;
    const prefix = "/proc/self/fd/";
    for i in [0..prefix.len) { link[i] = prefix[i]; }
    var n = prefix.len;
    var digits: [12]u8 = undefined;
    var k: usize = 0;
    var v = fd as u32;
    while (true) {
        digits[k] = '0' + #trunc(u8, v % 10);
        k += 1;
        v /= 10;
        if (v == 0) break;
    }
    while (k > 0) {
        k -= 1;
        link[n] = digits[k];
        n += 1;
    }
    link[n] = 0;
    const len = readlink(#ptr_from_int([*:0]const u8, #int_from_ptr(&link)), resolved, 4095);
    if (len < 0) return null;
    resolved[len as usize] = 0;
    return #ptr_from_int([*:0]u8, #int_from_ptr(resolved));
}

// fcntl(fd, cmd, ...)：参数同 open 的模式，在第三个寄存器
export fn fcntl(fd: i32, cmd: i32, arg: usize) i32 {
    return int(call(.fcntl, s(fd), s(cmd), arg));
}

// 同 fcntl：可变的那个参数和定长的在同一个寄存器
export fn ioctl(fd: i32, request: usize, arg: usize) i32 {
    return int(call(.ioctl, s(fd), request, arg));
}

export fn fsync(fd: i32) i32 {
    return int(call(.fsync, s(fd), 0, 0));
}

export fn ftruncate(fd: i32, n: i64) i32 {
    return int(check(abi.ftruncate(s(fd), n)));
}

export fn ftruncate64(fd: i32, n: i64) i32 {
    return ftruncate(fd, n);
}

export fn flock(fd: i32, op: i32) i32 {
    return int(call(.flock, s(fd), s(op), 0));
}

export fn pipe2(fds: *[2]i32, flags: i32) i32 {
    return int(call(.pipe2, #int_from_ptr(fds), s(flags), 0));
}

export fn pipe(fds: *[2]i32) i32 {
    return pipe2(fds, 0);
}

// dup3 在两个一样时报 EINVAL：dup2 是看 fd 开着没有、原样返回
export fn dup2(fd: i32, target: i32) i32 {
    if (fd == target) return if (fcntl(fd, 1, 0) < 0) -1 else fd; // F_GETFD
    return int(call(.dup3, s(fd), s(target), 0));
}

// 毫秒的超时换成 timespec（负的是一直等）
pub export fn poll(fds: *anyopaque, n: usize, timeout: i32) i32 {
    var ts = [2]i64{ (timeout / 1000) as i64, (timeout % 1000) as i64 * 1000000 };
    return int(call6(.ppoll, #int_from_ptr(fds), n, if (timeout < 0) 0 else #int_from_ptr(&ts), 0, 8, 0));
}

export fn epoll_create1(flags: i32) i32 {
    return int(call(.epoll_create1, s(flags), 0, 0));
}

export fn epoll_ctl(ep: i32, op: i32, fd: i32, ev: *anyopaque) i32 {
    return int(call6(.epoll_ctl, s(ep), s(op), s(fd), #int_from_ptr(ev), 0, 0));
}

// 新的架构上没有 epoll_wait，都用 epoll_pwait（不换信号的掩码）
export fn epoll_wait(ep: i32, evs: *anyopaque, most: i32, ms: i32) i32 {
    return int(call6(.epoll_pwait, s(ep), #int_from_ptr(evs), s(most), s(ms), 0, 0));
}

export fn eventfd(initval: u32, flags: i32) i32 {
    return int(call(.eventfd2, initval, s(flags), 0));
}

export fn inotify_init1(flags: i32) i32 {
    return int(call(.inotify_init1, s(flags), 0, 0));
}

export fn inotify_add_watch(fd: i32, path: [*:0]const u8, mask: u32) i32 {
    return int(call(.inotify_add_watch, s(fd), #int_from_ptr(path), mask));
}

// ---------------------------------------------------------------- 内存映射

export fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize { // 失败是 MAP_FAILED（-1）
    return #bit_cast(usize, check(abi.mmap(p(addr), len, s(prot), s(flags), s(fd), off)));
}

export fn mmap64(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize {
    return mmap(addr, len, prot, flags, fd, off);
}

export fn munmap(addr: usize, len: usize) i32 {
    return int(call(.munmap, addr, len, 0));
}

export fn mprotect(addr: *anyopaque, len: usize, prot: i32) i32 {
    return int(call(.mprotect, #int_from_ptr(addr), len, s(prot)));
}

export fn madvise(addr: *anyopaque, len: usize, advice: i32) i32 {
    return int(call(.madvise, #int_from_ptr(addr), len, s(advice)));
}

// ---------------------------------------------------------------- 目录流（getdents64 的记录就是 glibc 的 struct dirent64）

const Dir = struct { pos: usize = 0, len: usize = 0, fd: i32, pad: u32 = 0, buf: [8192]u8 = undefined }; // buf 在第 24 字节：记录里的 u64 按 8 对齐

export fn opendir(path: [*:0]const u8) ?*Dir {
    const fd = open(path, arch.o_directory | 0x80000, 0); // O_DIRECTORY | O_CLOEXEC
    if (fd < 0) return null;
    const block = malloc(#size_of(Dir)) ?? {
        _ = close(fd);
        return null;
    };
    const d = #ptr_from_int(*Dir, #int_from_ptr(block));
    d.fd = fd;
    d.pos = 0;
    d.len = 0;
    return d;
}

export fn readdir(d: *Dir) ?[*]u8 {
    if (d.pos >= d.len) {
        const n = call(.getdents64, s(d.fd), #int_from_ptr(&d.buf), d.buf.len);
        if (n <= 0) return null; // 读完了（0）或出错（errno 已设）
        d.pos = 0;
        d.len = n as usize;
    }
    const entry: [*]u8 = #ptr_from_int([*]u8, #int_from_ptr(&d.buf) + d.pos);
    d.pos += #ptr_from_int(*const u16, #int_from_ptr(entry) + 16).* as usize; // d_reclen（本机字节序：s390x 是大端；记录按 8 对齐）
    return entry;
}

export fn readdir64(d: *Dir) ?[*]u8 {
    return readdir(d);
}

export fn closedir(d: *Dir) i32 {
    const fd = d.fd;
    free(#ptr_from_int([*]u8, #int_from_ptr(d)));
    return close(fd);
}

export fn getpagesize() i32 {
    return 4096;
}

export fn dirfd(d: *Dir) i32 {
    return d.fd;
}
