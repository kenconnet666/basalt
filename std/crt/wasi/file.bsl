//*
不链 C 库的 wasm32-wasi 程序的文件、目录、标准输出（同 linux/file.bsl、stdio.bsl）：路径先落到 preopen 的目录上（sys.resolve），
再调 WASI 的 path_* / fd_*。open 的标志、stat、dirent 的布局照 wasi-libc 的（std 的 posix.bsl 按它们读）。
*//

import .wasi;
import .wasi.{Errno, Iovec, Filestat};
import .sys.{fail, check, set_errno, malloc, free, resolve};

const at_fdcwd: i32 = -2;
const lookup_follow: u32 = 1; // 跟随符号链接

// ---------------------------------------------------------------- 打开、读写

// wasi-libc 的 open 标志：访问方式在高位，oflags 在第 12 位起，fdflags 在低 5 位，O_NOFOLLOW 是 0x01000000
export fn openat(dir: i32, path: [*:0]const u8, flags: i32, mode: u32) i32 {
    _ = mode; // WASI 没有权限位
    const w = resolve(dir, path) ?? return fail(wasi.errno_notcapable);
    var st: wasi.Fdstat = undefined;
    if (wasi.fd_fdstat_get(w.fd, &st) != 0) return fail(wasi.errno_badf);
    const f = #bit_cast(u32, flags);
    const oflags: u16 = #trunc(u16, (f >> 12) & 0xf);
    const fdflags: u16 = #trunc(u16, f & 0x1f);
    const follow: u32 = if (f & 0x01000000 != 0) 0 else lookup_follow;
    var fd: u32 = 0;
    const e = wasi.path_open(
        w.fd, follow, w.path.ptr, w.path.len, oflags, st.rights_inheriting & allowed(flags), st.rights_inheriting,
        fdflags, &fd
    );
    if (e != 0) return fail(e);
    return #bit_cast(i32, fd);
}

// 照打开的方式要权限（同 wasi-libc）：只读的也要上“能写”的话，文件夹打不开（error.is_dir），列不出、删不掉
fn allowed(flags: i32) u64 {
    const reads: u64 = 1 << 1 | 1 << 14; // fd_read、fd_readdir
    const writes: u64 = 1 << 0 | 1 << 6 | 1 << 8 | 1 << 22; // fd_datasync、fd_write、fd_allocate、fd_filestat_set_size
    var out = ~(reads | writes);
    if (flags & 0x04000000 != 0) out |= reads;
    if (flags & 0x10000000 != 0) out |= writes;
    return out;
}

export fn open(path: [*:0]const u8, flags: i32, mode: u32) i32 {
    return openat(at_fdcwd, path, flags, mode);
}

export fn close(fd: i32) i32 {
    return check(wasi.fd_close(#bit_cast(u32, fd)));
}

export fn read(fd: i32, buf: [*]u8, n: usize) isize {
    const iov = [1]Iovec{.{ .buf = #int_from_ptr(buf), .len = n }};
    var got: usize = 0;
    const e = wasi.fd_read(#bit_cast(u32, fd), &iov, 1, &got);
    return if (e != 0) fail(e) else #bit_cast(isize, got);
}

export fn write(fd: i32, data: [*]const u8, n: usize) isize {
    const iov = [1]Iovec{.{ .buf = #int_from_ptr(data), .len = n }};
    var put: usize = 0;
    const e = wasi.fd_write(#bit_cast(u32, fd), &iov, 1, &put);
    return if (e != 0) fail(e) else #bit_cast(isize, put);
}

export fn pread(fd: i32, buf: [*]u8, n: usize, off: i64) isize {
    const iov = [1]Iovec{.{ .buf = #int_from_ptr(buf), .len = n }};
    var got: usize = 0;
    const e = wasi.fd_pread(#bit_cast(u32, fd), &iov, 1, #bit_cast(u64, off), &got);
    return if (e != 0) fail(e) else #bit_cast(isize, got);
}

export fn pread64(fd: i32, buf: [*]u8, n: usize, off: i64) isize {
    return pread(fd, buf, n, off);
}

export fn pwrite(fd: i32, data: [*]const u8, n: usize, off: i64) isize {
    const iov = [1]Iovec{.{ .buf = #int_from_ptr(data), .len = n }};
    var put: usize = 0;
    const e = wasi.fd_pwrite(#bit_cast(u32, fd), &iov, 1, #bit_cast(u64, off), &put);
    return if (e != 0) fail(e) else #bit_cast(isize, put);
}

export fn pwrite64(fd: i32, data: [*]const u8, n: usize, off: i64) isize {
    return pwrite(fd, data, n, off);
}

export fn lseek(fd: i32, off: i64, whence: i32) i64 {
    var at: u64 = 0;
    const e = wasi.fd_seek(#bit_cast(u32, fd), off, #trunc(u8, #bit_cast(u32, whence)), &at); // SEEK_SET / CUR / END 同 WASI 的 0 / 1 / 2
    return if (e != 0) fail(e) as i64 else #bit_cast(i64, at);
}

export fn fsync(fd: i32) i32 {
    const e = wasi.fd_sync(#bit_cast(u32, fd));
    return if (e != 0) fail(e) as i32 else 0;
}

export fn ftruncate(fd: i32, n: i64) i32 {
    const e = wasi.fd_filestat_set_size(#bit_cast(u32, fd), #bit_cast(u64, n));
    return if (e != 0) fail(e) as i32 else 0;
}

export fn lseek64(fd: i32, off: i64, whence: i32) i64 {
    return lseek(fd, off, whence);
}

// ---------------------------------------------------------------- stat
// wasi-libc 的 struct stat：dev、ino、nlink（各 8 字节）、mode（24）、uid、gid、补齐、rdev、size（48）、blksize、blocks、
// atim（72）、mtim（88）、ctim（104）、三个保留，共 144 字节

fn mode_of(filetype: u8) u32 {
    return switch (filetype) {
        wasi.ft_directory => 0o040755,
        wasi.ft_regular_file => 0o100644,
        wasi.ft_symbolic_link => 0o120777,
        wasi.ft_character_device => 0o020666,
        1 => 0o060666, // 块设备
        5, 6 => 0o140666, // 套接字
        else => 0,
    };
}

fn fill_stat(fs: *const Filestat, st: usize) void {
    const out: [*]u8 = #ptr_from_int([*]u8, st);
    for i in [0..144) { out[i] = 0; }
    #ptr_from_int(*u64, st).* = fs.dev;
    #ptr_from_int(*u64, st + 8).* = fs.ino;
    #ptr_from_int(*u64, st + 16).* = fs.nlink;
    #ptr_from_int(*u32, st + 24).* = mode_of(fs.filetype);
    #ptr_from_int(*u64, st + 48).* = fs.size;
    const times = [3]u64{ fs.atim, fs.mtim, fs.ctim };
    for t, k in times, [0..) {
        #ptr_from_int(*u64, st + 72 + 16 * k).* = t / 1000000000;
        #ptr_from_int(*u64, st + 80 + 16 * k).* = t % 1000000000;
    }
}

export fn fstatat(dir: i32, path: [*:0]const u8, st: *anyopaque, flags: i32) i32 {
    var fs: Filestat = undefined;
    if (path[0] == 0 and flags & 0x1000 != 0) { // AT_EMPTY_PATH：fd 自己（wasi-libc 的 fstat 那样）
        const e = wasi.fd_filestat_get(#bit_cast(u32, dir), &fs);
        if (e != 0) return fail(e);
    } else {
        const w = resolve(dir, path) ?? return fail(wasi.errno_notcapable);
        const follow: u32 = if (flags & 0x100 != 0) 0 else lookup_follow; // AT_SYMLINK_NOFOLLOW
        const e = wasi.path_filestat_get(w.fd, follow, w.path.ptr, w.path.len, &fs);
        if (e != 0) return fail(e);
    }
    fill_stat(&fs, #int_from_ptr(st));
    return 0;
}

export fn fstat(fd: i32, st: *anyopaque) i32 {
    return fstatat(fd, "", st, 0x1000);
}

export fn stat(path: [*:0]const u8, st: *anyopaque) i32 {
    return fstatat(at_fdcwd, path, st, 0);
}

// times：null 是两个都设成现在（WASI 的 fst_flags：ATIM_NOW 2、MTIM_NOW 8；给了的按值 ATIM 1、MTIM 4）
export fn utimensat(dir: i32, path: [*:0]const u8, times: ?*const [2][2]i64, flags: i32) i32 {
    const w = resolve(dir, path) ?? return fail(wasi.errno_notcapable);
    const follow: u32 = if (flags & 0x100 != 0) 0 else lookup_follow;
    var atim: u64 = 0;
    var mtim: u64 = 0;
    var fst: u16 = 2 | 8;
    if (times) |t| {
        atim = #bit_cast(u64, t[0][0]) * 1000000000 + #bit_cast(u64, t[0][1]);
        mtim = #bit_cast(u64, t[1][0]) * 1000000000 + #bit_cast(u64, t[1][1]);
        fst = 1 | 4;
    }
    return check(wasi.path_filestat_set_times(w.fd, follow, w.path.ptr, w.path.len, atim, mtim, fst));
}

// ---------------------------------------------------------------- 目录项、改名、删除

export fn mkdir(path: [*:0]const u8, mode: u32) i32 {
    _ = mode;
    const w = resolve(at_fdcwd, path) ?? return fail(wasi.errno_notcapable);
    return check(wasi.path_create_directory(w.fd, w.path.ptr, w.path.len));
}

export fn unlink(path: [*:0]const u8) i32 {
    const w = resolve(at_fdcwd, path) ?? return fail(wasi.errno_notcapable);
    return check(wasi.path_unlink_file(w.fd, w.path.ptr, w.path.len));
}

export fn rmdir(path: [*:0]const u8) i32 {
    const w = resolve(at_fdcwd, path) ?? return fail(wasi.errno_notcapable);
    return check(wasi.path_remove_directory(w.fd, w.path.ptr, w.path.len));
}

export fn rename(old: [*:0]const u8, new: [*:0]const u8) i32 {
    const a = resolve(at_fdcwd, old) ?? return fail(wasi.errno_notcapable);
    const b = resolve(at_fdcwd, new) ?? return fail(wasi.errno_notcapable);
    return check(wasi.path_rename(a.fd, a.path.ptr, a.path.len, b.fd, b.path.ptr, b.path.len));
}

export fn readlink(path: [*:0]const u8, buf: [*]u8, n: usize) isize {
    const w = resolve(at_fdcwd, path) ?? return fail(wasi.errno_notcapable);
    var used: usize = 0;
    const e = wasi.path_readlink(w.fd, w.path.ptr, w.path.len, buf, n, &used);
    return if (e != 0) fail(e) else #bit_cast(isize, used);
}

// WASI 没有当前目录：同 wasi-libc，是根（相对路径落在 preopen 的 "." 上）
export fn getcwd(buf: ?[*]u8, n: usize) ?[*]u8 {
    if (n < 2) {
        set_errno(68); // ERANGE
        return null;
    }
    const out = buf ?? malloc(2) ?? return null;
    out[0] = '/';
    out[1] = 0;
    return out;
}

export fn chdir(path: [*:0]const u8) i32 {
    _ = path;
    return fail(wasi.errno_nosys);
}

// 不展开符号链接、不去掉 . / ..：给一份拷贝（WASI 程序里路径都是相对 preopen 的）
export fn realpath(path: [*:0]const u8, out: ?[*]u8) ?[*]u8 {
    var n: usize = 0;
    while (path[n] != 0) n += 1;
    const dst = out ?? malloc(n + 1) ?? return null;
    for i in [0 .. (n + 1)) { dst[i] = path[i]; }
    return dst;
}

// ---------------------------------------------------------------- 描述符

export fn isatty(fd: i32) i32 {
    var st: wasi.Fdstat = undefined;
    if (wasi.fd_fdstat_get(#bit_cast(u32, fd), &st) != 0) return 0;
    return if (st.filetype == wasi.ft_character_device) 1 else 0;
}

// F_GETFD / F_SETFD（WASI 没有 exec：总是 0），F_GETFL / F_SETFL（fdflags）
export fn fcntl(fd: i32, cmd: i32, arg: usize) i32 {
    var st: wasi.Fdstat = undefined;
    return switch (cmd) {
        1, 2 => 0,
        3 => if (wasi.fd_fdstat_get(#bit_cast(u32, fd), &st) != 0) fail(wasi.errno_badf) else st.flags as i32,
        4 => check(wasi.fd_fdstat_set_flags(#bit_cast(u32, fd), #trunc(u16, arg & 0x1f))),
        else => fail(wasi.errno_inval),
    };
}

export fn dup2(fd: i32, target: i32) i32 {
    if (fd == target) return fd;
    return fail(wasi.errno_nosys); // WASI 只有 fd_renumber（会关掉原来的）
}

export fn pipe(fds: *[2]i32) i32 {
    _ = fds;
    return fail(wasi.errno_nosys);
}

export fn pipe2(fds: *[2]i32, flags: i32) i32 {
    _ = .{ fds, flags };
    return fail(wasi.errno_nosys);
}

// ---------------------------------------------------------------- 目录流（fd_readdir：每项 24 字节的头——下一项的 cookie、ino、
// 名字的长度、类型——再跟名字；交给 std 的是 wasi-libc 的 struct dirent：ino、类型（8）、名字（9 起，0 结尾））

const Dir = struct { fd: i32, buf: [4096]u8, used: usize, at: usize, cookie: u64, entry: [9 + 256]u8 };

export fn opendir(path: [*:0]const u8) ?*Dir {
    const fd = openat(at_fdcwd, path, 0x2000 | 0x04000000, 0); // O_DIRECTORY | O_RDONLY
    if (fd < 0) return null;
    const p = malloc(#size_of(Dir)) ?? {
        _ = close(fd);
        return null;
    };
    const d = #ptr_from_int(*Dir, #int_from_ptr(p));
    d.fd = fd;
    d.used = 0;
    d.at = 0;
    d.cookie = 0;
    return d;
}

export fn dirfd(d: *Dir) i32 {
    return d.fd;
}

export fn closedir(d: *Dir) i32 {
    const r = close(d.fd);
    free(#ptr_from_int([*]u8, #int_from_ptr(d)));
    return r;
}

fn u64_at(b: [*]const u8) u64 {
    var v: u64 = 0;
    for i in [0..8) { v |= (b[i] as u64) << ((8 * i) as u6); }
    return v;
}

export fn readdir(d: *Dir) ?*anyopaque {
    while (true) {
        const left = d.used - d.at;
        const full = d.used == d.buf.len;
        if (left >= 24) {
            const h: [*]const u8 = d.buf[d.at..].ptr;
            const namelen = #trunc(usize, u64_at(h + 16) & 0xffffffff);
            if (left >= 24 + namelen) {
                d.cookie = u64_at(h);
                d.at += 24 + namelen;
                if (namelen > 255) continue; // 名字太长：跳过
                const ino = u64_at(h + 8);
                for i in [0..8) { d.entry[i] = #trunc(u8, ino >> ((8 * i) as u6)); }
                d.entry[8] = h[20];
                for i in [0..namelen) { d.entry[9 + i] = h[24 + i]; }
                d.entry[9 + namelen] = 0;
                return &d.entry;
            }
        }
        if (d.used != 0 and !full) return null; // 上次没读满：读完了
        var used: usize = 0;
        const e = wasi.fd_readdir(#bit_cast(u32, d.fd), &d.buf, d.buf.len, d.cookie, &used);
        if (e != 0) {
            _ = fail(e);
            return null;
        }
        if (used == 0) return null;
        d.used = used;
        d.at = 0;
    }
}

// ---------------------------------------------------------------- 标准输出（std 经 fwrite、fflush 写；这里不攒，直接写出去）

const File = struct { fd: i32 };
var out_file = File{ .fd = 1 };
var err_file = File{ .fd = 2 };

@export("stdout")
var stdout_ptr: usize = 0;
@export("stderr")
var stderr_ptr: usize = 0;

pub fn init_stdio() void {
    stdout_ptr = #int_from_ptr(&out_file);
    stderr_ptr = #int_from_ptr(&err_file);
}

export fn fwrite(data: [*]const u8, size: usize, count: usize, f: *File) usize {
    const total = size * count;
    var done: usize = 0;
    while (done < total) {
        const n = write(f.fd, data + done, total - done);
        if (n <= 0) break;
        done += #bit_cast(usize, n);
    }
    return if (size == 0) 0 else done / size;
}

export fn fflush(f: ?*File) i32 {
    _ = f;
    return 0;
}

export fn setvbuf(f: *File, buf: ?[*]u8, mode: i32, size: usize) i32 {
    _ = .{ f, buf, mode, size };
    return 0;
}

// 毫秒的超时：WASI 的 poll_oneoff 管不了任意的 fd，这里只处理纯睡眠（n == 0）；有 fd 时当作都就绪
export fn poll(fds: [*][2]i32, n: usize, timeout: i32) i32 {
    if (n == 0) {
        if (timeout > 0) _ = sleep_ns(#bit_cast(u32, timeout) as u64 * 1000000);
        return 0;
    }
    for i in [0..n) { fds[i][1] = (fds[i][1] & 0xffff) | ((fds[i][1] & 0xffff) << 16); } // revents = events
    return #bit_cast(i32, #trunc(u32, n));
}

// 睡 ns 纳秒：poll_oneoff 订一个相对的时钟事件（subscription 48 字节：userdata、tag 0、clock 的 id、超时、精度、flags）
pub fn sleep_ns(ns: u64) Errno {
    var sub = [6]u64{ 0, 0, 1, ns, 0, 0 }; // [2] 的低 32 位是时钟（CLOCK_MONOTONIC），[3] 是超时
    var ev = [4]u64{ 0, 0, 0, 0 };
    var count: usize = 0;
    return wasi.poll_oneoff(&sub, &ev, 1, &count);
}
