//*
wasm32-wasi：WASI 没有的那几个 POSIX 函数给失败的桩（errno 是 ENOSYS），std 的 posix 那条路照常编得过，用到时报错（链 wasi-libc 时
补它没有的，不链 C 库时同文件夹的 sys / file / process 给别的）——
WASI（preview1）没有进程、信号、套接字的建立、inotify、eventfd、文件锁、线程的名字。selfhost/front/load/runtime.bsl 在 wasm32 上当运行时
的叶子读（同 std.crt 给不链 C 库的程序补 C 库的那几样，签名照 std/crt/linux 的：wasm-ld 按函数的类型链，对不上的调用会变成陷阱）
*//

const enosys: i32 = 52; // WASI 的 ENOSYS

extern fn __errno_location() *i32;

fn fail() i32 {
    __errno_location().* = enosys;
    return -1;
}

// ---------------------------------------------------------------- 进程（std.io.process 的 posix_spawn 那条路）

export fn posix_spawn(
    pid: *i32, file: [*:0]const u8, fa: ?*[10]u64, attr: ?*[42]u64, argv: [*]?[*:0]const u8, envp: ?[*]?[*:0]const u8
) i32 {
    _ = .{ pid, file, fa, attr, argv, envp };
    return enosys;
}

export fn posix_spawnp(
    pid: *i32, file: [*:0]const u8, fa: ?*[10]u64, attr: ?*[42]u64, argv: [*]?[*:0]const u8, envp: ?[*]?[*:0]const u8
) i32 {
    _ = .{ pid, file, fa, attr, argv, envp };
    return enosys;
}

export fn posix_spawn_file_actions_init(fa: *[10]u64) i32 {
    _ = fa;
    return 0;
}

export fn posix_spawn_file_actions_destroy(fa: *[10]u64) i32 {
    _ = fa;
    return 0;
}

export fn posix_spawn_file_actions_addopen(fa: *[10]u64, fd: i32, path: [*:0]const u8, flags: i32, mode: u32) i32 {
    _ = .{ fa, fd, path, flags, mode };
    return 0;
}

export fn posix_spawn_file_actions_adddup2(fa: *[10]u64, fd: i32, to: i32) i32 {
    _ = .{ fa, fd, to };
    return 0;
}

export fn posix_spawn_file_actions_addchdir_np(fa: *[10]u64, path: [*:0]const u8) i32 {
    _ = .{ fa, path };
    return 0;
}

export fn posix_spawnattr_init(attr: *[42]u64) i32 {
    _ = attr;
    return 0;
}

export fn posix_spawnattr_destroy(attr: *[42]u64) i32 {
    _ = attr;
    return 0;
}

export fn posix_spawnattr_setflags(attr: *[42]u64, flags: i16) i32 {
    _ = .{ attr, flags };
    return 0;
}

export fn posix_spawnattr_setpgroup(attr: *[42]u64, pgroup: i32) i32 {
    _ = .{ attr, pgroup };
    return 0;
}

export fn posix_spawnattr_setsigdefault(attr: *[42]u64, set: *const [16]u64) i32 {
    _ = .{ attr, set };
    return 0;
}

export fn waitpid(pid: i32, status: ?*anyopaque, options: i32) i32 {
    _ = .{ pid, status, options };
    return fail();
}

export fn shutdown(s: i32, how: i32) i32 {
    _ = .{ s, how };
    return fail();
}

export fn waitid(kind: i32, id: u32, info: ?*anyopaque, options: i32) i32 {
    _ = .{ kind, id, info, options };
    return fail();
}

export fn kill(pid: i32, sig: i32) i32 {
    _ = .{ pid, sig };
    return fail();
}

// ---------------------------------------------------------------- 内存、文件、线程

// 线性内存还不回去：当成功（只是不退还物理内存）
export fn madvise(addr: *anyopaque, len: usize, advice: i32) i32 {
    _ = .{ addr, len, advice };
    return 0;
}

export fn flock(fd: i32, op: i32) i32 {
    _ = .{ fd, op };
    return fail();
}

export fn pthread_setname_np(t: usize, name: [*:0]const u8) i32 {
    _ = .{ t, name };
    return 0; // 名字只给调试器看：当成功
}

export fn eventfd(initval: u32, flags: i32) i32 {
    _ = .{ initval, flags };
    return fail();
}

export fn inotify_init1(flags: i32) i32 {
    _ = flags;
    return fail();
}

export fn inotify_add_watch(fd: i32, path: [*:0]const u8, mask: u32) i32 {
    _ = .{ fd, path, mask };
    return fail();
}

// C 的变参在 wasm 上是固定的参数加一个指向参数区的指针
export fn syscall(n: isize, va: ?*anyopaque) isize {
    _ = .{ n, va };
    return fail();
}

// ---------------------------------------------------------------- 套接字（WASI preview1 只能用宿主给的，建不了）

export fn socket(af: i32, kind: i32, proto: i32) i32 {
    _ = .{ af, kind, proto };
    return fail();
}

export fn bind(fd: i32, addr: *const anyopaque, len: u32) i32 {
    _ = .{ fd, addr, len };
    return fail();
}

export fn connect(fd: i32, addr: *const anyopaque, len: u32) i32 {
    _ = .{ fd, addr, len };
    return fail();
}

export fn listen(fd: i32, backlog: i32) i32 {
    _ = .{ fd, backlog };
    return fail();
}

export fn setsockopt(fd: i32, level: i32, name: i32, val: *const anyopaque, len: u32) i32 {
    _ = .{ fd, level, name, val, len };
    return fail();
}

export fn getsockname(fd: i32, addr: *anyopaque, len: *u32) i32 {
    _ = .{ fd, addr, len };
    return fail();
}

export fn getpeername(fd: i32, addr: *anyopaque, len: *u32) i32 {
    _ = .{ fd, addr, len };
    return fail();
}

export fn sendto(fd: i32, buf: [*]const u8, len: usize, flags: i32, to: ?*const anyopaque, tolen: u32) isize {
    _ = .{ fd, buf, len, flags, to, tolen };
    return fail();
}

export fn recvfrom(fd: i32, buf: [*]u8, len: usize, flags: i32, from: ?*anyopaque, fromlen: ?*anyopaque) isize {
    _ = .{ fd, buf, len, flags, from, fromlen };
    return fail();
}

export fn send(fd: i32, buf: [*]const u8, len: usize, flags: i32) isize {
    _ = .{ fd, buf, len, flags };
    return fail();
}

export fn recv(fd: i32, buf: [*]u8, len: usize, flags: i32) isize {
    _ = .{ fd, buf, len, flags };
    return fail();
}
