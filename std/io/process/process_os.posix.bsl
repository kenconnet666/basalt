// 子进程和本进程的系统部分（process.bsl 用）：Linux、macOS、安卓（Windows 的在 process_os.windows.bsl）

import builtin;
import std.core.mem;
import std.core.c.{span, dupe_z, free_z};
import std.heap;
import std.sys.posix;
import std.core.collections.{List, RawList};
import ..fs.{File};

// ---------------------------------------------------------------- 接口：起、等、结束

// 起子进程（posix_spawn）；detached：自己一个会话
pub fn os_spawn(cmd: *const Command, overlapped: bool, detached: bool) !Child {
    _ = overlapped;
    return spawn_posix(cmd, detached);
}

// 后台进程起好以后：不 waitpid（它先退的话留个僵尸进程，等这个进程退了由 init 收）
pub fn os_release(c: Child) void {
    _ = c;
}

pub fn os_try_wait(c: *Child) ?u32 {
    var status: i32 = 0;
    const r = waitpid(c.handle as i32, &status, 1); // WNOHANG
    if (r == 0) return null;
    end_terminal(c);
    if (r < 0) return 255; // 已经被收掉了之类
    return exit_code(status);
}

pub fn os_wait(c: *Child) u32 {
    var status: i32 = 0;
    while (waitpid(c.handle as i32, &status, 0) < 0) {
        if (posix.errno() == 4) continue; // EINTR
        status = 255 << 8; // 已经被收掉了之类
        break;
    }
    end_terminal(c);
    return exit_code(status);
}

fn end_terminal(c: *Child) void {
    if (c.terminal) |t| t.end();
    c.terminal = null;
}

// 整个进程组（它起的进程一起）
pub fn os_kill(c: *Child) void {
    _ = kill(-(c.handle as i32), 9); // SIGKILL 发给整组
}

// 马上结束本进程：_exit 直接是系统调用，不跑 atexit、不冲 C 的缓冲
pub fn os_exit_now(code: u8) noreturn {
    sys_exit(code as i32);
}

// 不收掉子进程、限时等它结束：等 pidfd 可读（Linux 5.3 以后；开不了的旧内核、macOS 不限时）
pub const ExitWatch = struct {
    pidfd: i32 = -1,

    pub fn open(c: *const Child) ExitWatch {
        if (posix.darwin) return .{};
        return .{ .pidfd = syscall(434, c.handle as i32, 0 as u32) as i32 }; // pidfd_open
    }

    pub fn deinit(self: *ExitWatch) void {
        if (self.pidfd >= 0) _ = close(self.pidfd);
    }

    // 在 ms 毫秒里结束了是 true
    pub fn exited_within(self: *const ExitWatch, c: *const Child, ms: u32) bool {
        _ = c;
        if (self.pidfd < 0) return true;
        var p = PollFd{ .fd = self.pidfd, .events = 1, .revents = 0 }; // POLLIN：进程结束时可读
        while (true) {
            const r = poll(&p, 1, ms as i32);
            if (r >= 0) return r > 0;
            if (posix.errno() != 4) return true; // 不是 EINTR：等不了，当它结束了
        }
    }
};

const PollFd = struct {
    fd: i32,
    events: i16,
    revents: i16,
};

// waitpid 的状态 → 退出码（被信号结束的是 128 + 信号号）
fn exit_code(status: i32) u32 {
    if ((status & 0x7f) == 0) return ((status >> 8) & 0xff) as u32;
    return 128 + ((status & 0x7f) as u32);
}

// ---------------------------------------------------------------- 接口：本进程

// main 拿到的 argv（运行时记下的）
pub fn os_args(a: mem.Allocator) !Args {
    var argc: i32 = 0;
    const argv = bs_rt_args(&argc) ?? return .{ .list = &.{}, .bytes = &.{} };
    var total: usize = 0;
    for i in [0 .. argc as usize) { total += span(argv[i]).len; }
    const bytes = mem.alloc(a, u8, total);
    const list = mem.alloc(a, []const u8, argc as usize);
    var at: usize = 0;
    for i in [0 .. argc as usize) {
        const s = span(argv[i]);
        const dest = bytes[at .. at + s.len];
        mem.copy(dest, s);
        list[i] = dest;
        at += s.len;
    }
    return .{ .list, .bytes };
}

pub fn os_cwd(a: mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const p = getcwd(&buf, buf.len) ?? return mem.dupe(a, u8, ".");
    return mem.dupe(a, u8, span(p));
}

pub fn os_set_cwd(path: []const u8) !void {
    const a = heap.gpa();
    const z = dupe_z(a, path);
    defer free_z(a, z);
    if (chdir(z.ptr) != 0) return error.not_found;
}

// TMPDIR，没有时是 /tmp（安卓是 /data/local/tmp）
pub fn os_temp_dir(a: mem.Allocator) ![]u8 {
    if (try os_env_var(a, "TMPDIR")) |d| {
        if (d.len != 0) return d;
        mem.free(a, d);
    }
    return mem.dupe(a, u8, if (posix.bionic) "/data/local/tmp" else "/tmp");
}

// Linux 读 /proc/self/exe 这个链接；macOS 没有 /proc：dyld 给的路径（可能经符号链接、带 ..），realpath 理成真的全路径
pub fn os_exe_path(a: mem.Allocator) !?[]u8 {
    if (posix.darwin) {
        var raw: [4096]u8 = undefined;
        var size: u32 = raw.len as u32;
        if (_NSGetExecutablePath(&raw, &size) != 0) return null;
        var real: [4096]u8 = undefined;
        const p: [*:0]const u8 = realpath(&raw, &real) ?? (&raw as [*:0]const u8); // 理不了（不大可能）就用 dyld 给的
        return mem.dupe(a, u8, span(p));
    }
    var buf: [4096]u8 = undefined;
    const n = readlink("/proc/self/exe", &buf, buf.len);
    if (n <= 0 or (n as usize) >= buf.len) return null;
    return mem.dupe(a, u8, buf[0 .. n as usize]);
}

// ---------------------------------------------------------------- 接口：环境变量

pub fn os_env_var(a: mem.Allocator, name: []const u8) !?[]u8 {
    var local: [256]u8 = undefined;
    const z = if (name.len < local.len) local[0 .. name.len + 1] else mem.alloc(a, u8, name.len + 1);
    defer if (name.len >= local.len) mem.free(a, z);
    mem.copy(z[0..name.len], name);
    z[name.len] = 0;
    const v = getenv(z.ptr) ?? return null;
    return mem.dupe(a, u8, span(v));
}

pub fn os_set_env(name: []const u8, value: ?[]const u8) !void {
    const a = heap.gpa();
    const zname = dupe_z(a, name);
    defer free_z(a, zname);
    if (value != null) {
        const zval = dupe_z(a, value);
        defer free_z(a, zval);
        if (setenv(zname.ptr, zval.ptr, 1) != 0)
            return if (posix.errno() == posix.enomem) error.out_of_memory else error.invalid_argument;
    } else {
        if (unsetenv(zname.ptr) != 0) return error.invalid_argument;
    }
}

// 一项一个 "名字=值" 接到 bytes 后面，ends 记每项的 [开头, 末尾)：C 的 environ
pub fn os_environ(a: mem.Allocator, bytes: *RawList(u8), ends: *RawList(usize)) !void {
    const env = posix.environment() ?? return;
    var k: usize = 0;
    while (env[k]) |s| : (k += 1) {
        ends.push(a, bytes.items.len);
        bytes.append_slice(a, span(s));
        ends.push(a, bytes.items.len);
    }
}

// ---------------------------------------------------------------- 起进程（posix_spawn）

fn spawn_posix(cmd: *const Command, detached: bool) !Child {
    const a = heap.gpa();
    // argv：以 0 结尾的副本，再一个以 null 结尾的指针表
    var strings = List(u8).init(a);
    defer strings.deinit();
    var offsets = List(usize).init(a);
    defer offsets.deinit();
    for arg in cmd.argv {
        for ch in arg { if (ch == 0) return error.invalid_argument; }
        offsets.push(strings.items.len);
        strings.append_slice(arg);
        strings.push(0);
    }
    var argv: RawList(?[*:0]const u8) = .{};
    defer argv.deinit(a);
    for off in offsets.items { argv.push(a, (strings.items.ptr + off) as [*:0]const u8); }
    argv.push(a, null);
    var dir_z = List(u8).init(a);
    defer dir_z.deinit();
    if (cmd.cwd) |d| {
        for ch in d { if (ch == 0) return error.invalid_argument; }
        dir_z.append_slice(d);
        dir_z.push(0);
    }
    var prog_z = List(u8).init(a);
    defer prog_z.deinit();
    if (cmd.program) |p| {
        for ch in p { if (ch == 0) return error.invalid_argument; }
        prog_z.append_slice(p);
        prog_z.push(0);
    }

    // 环境：没有要改的就是这个进程的
    var env_arena = mem.Arena.init(a);
    defer env_arena.deinit();
    var envp = posix.environment();
    if (cmd.env.len != 0) {
        const al = env_arena.allocator();
        const entries = try child_env(al, cmd.env);
        const table = mem.alloc(al, ?[*:0]const u8, entries.len + 1);
        for x, k in entries, [0..) { table[k] = dupe_z(al, x).ptr; }
        table[entries.len] = null;
        envp = table.ptr;
    }

    var actions: [10]u64 = undefined; // posix_spawn_file_actions_t（glibc 上 80 字节）
    var attr: [42]u64 = undefined; // posix_spawnattr_t（336 字节）
    if (posix_spawn_file_actions_init(&actions) != 0) return error.out_of_memory;
    defer _ = posix_spawn_file_actions_destroy(&actions);
    if (posix_spawnattr_init(&attr) != 0) return error.out_of_memory;
    defer _ = posix_spawnattr_destroy(&attr);
    if (detached or cmd.terminal != null) { // POSIX_SPAWN_SETSID：自己一个会话（后台的不跟终端；伪终端里的拿它当控制终端）
        _ = posix_spawnattr_setflags(&attr, if (posix.darwin) 0x400 else 0x80);
    } else {
        _ = posix_spawnattr_setflags(&attr, 2); // POSIX_SPAWN_SETPGROUP
        _ = posix_spawnattr_setpgroup(&attr, 0); // 自己一个进程组（kill 整组）
    }

    var pipes: [3][2]i32 = .{ .{ -1, -1 }, .{ -1, -1 }, .{ -1, -1 } };
    defer {
        for i in [0..3) { // 子进程那头起完就不要了（父进程这头交给 Child）
            const child_end = if (i == 0) pipes[i][0] else pipes[i][1];
            if (child_end >= 0) _ = close(child_end);
        }
    }
    errdefer {
        for i in [0..3) { // 没起成：父进程这头也关掉
            const parent_end = if (i == 0) pipes[i][1] else pipes[i][0];
            if (parent_end >= 0) _ = close(parent_end);
        }
    }
    var term: ?*Terminal = null;
    errdefer if (term) |t| t.end();
    var term_name: [128]u8 = undefined;
    var term_in = File{ .handle = -1 };
    var term_out = File{ .handle = -1 };
    errdefer {
        if (term_in.handle >= 0) _ = close(term_in.handle as i32);
        if (term_out.handle >= 0) _ = close(term_out.handle as i32);
    }
    if (cmd.terminal) |size| {
        const t = try open_terminal(size, &term_name);
        term = t;
        term_in = try terminal_end(t);
        term_out = try terminal_end(t);
        const path: [*:0]const u8 = #ptr_from_int([*:0]const u8, #int_from_ptr(&term_name));
        if (posix_spawn_file_actions_addopen(&actions, 0, path, posix.o_rdwr, 0) != 0
            or posix_spawn_file_actions_adddup2(&actions, 0, 1) != 0
            or posix_spawn_file_actions_adddup2(&actions, 0, 2) != 0) return error.out_of_memory;
    }
    const modes: [3]Stdio = if (cmd.terminal != null) .{ .inherit, .inherit, .inherit } // 上面接好了
        else .{ cmd.stdin, cmd.stdout, cmd.stderr };
    const dev_null = "/dev/null";
    for i in [0..3) {
        switch (modes[i]) {
            .inherit => {},
            .ignore => {
                if (posix_spawn_file_actions_addopen(
                    &actions, i as i32, dev_null.ptr as [*:0]const u8, if (i == 0) 0 else 1, 0
                ) != 0)
                    return error.out_of_memory; // O_RDONLY / O_WRONLY
            },
            .pipe => {
                if (posix.pipe_cloexec(&pipes[i]) != 0) return error.system_resources; // CLOEXEC：父进程这头不会漏给子进程
                const child_end = if (i == 0) pipes[i][0] else pipes[i][1];
                if (posix_spawn_file_actions_adddup2(&actions, child_end, i as i32) != 0) return error.out_of_memory;
            },
        }
    }
    var path = if (cmd.program != null) prog_z.items.ptr as [*:0]const u8 else argv.items[0].!;
    var sh_argv = List(?[*:0]const u8).init(a); // 安卓换目录时经 sh 起的那份
    defer sh_argv.deinit();
    if (cmd.cwd != null) {
        if (posix.bionic) {
            // Bionic 的 posix_spawn_file_actions_addchdir_np 要 API 34：经 sh 换目录再 exec（$0 是目录，"$@" 是程序和它的参数）
            sh_argv.append_slice(&.{
                "sh", "-c", "cd -- \"$0\" && exec \"$@\"", dir_z.items.ptr as [*:0]const u8, path
            });
            sh_argv.append_slice(argv.items[1..]); // argv 的末尾是 null
            path = "/system/bin/sh";
        } else if (posix_spawn_file_actions_addchdir_np(&actions, dir_z.items.ptr as [*:0]const u8) != 0) {
            return error.out_of_memory;
        }
    }
    var pid: i32 = 0;
    const args_ptr = if (sh_argv.items.len != 0) sh_argv.items.ptr else argv.items.ptr;
    var r = posix_spawnp(&pid, path, &actions, &attr, args_ptr, envp);
    // ETXTBSY：刚写完的可执行文件还有人持着写的句柄——这个进程里别的线程正在起的子进程（fork 和 exec 之间）复制了写它的那个句柄，
    // exec 时才关（CLOEXEC 也一样）。编译器在进程内链接、几个用例同时跑时碰得上（同 Go 的 #22315）：稍等再试，累计不到一秒
    var tries: u32 = 0;
    while (r == 26 and tries < 20) : (tries += 1) {
        _ = usleep(5000 * (tries + 1));
        r = posix_spawnp(&pid, path, &actions, &attr, args_ptr, envp);
    }
    if (r != 0) {
        if (r == 2 or r == 20) return error.not_found; // ENOENT / ENOTDIR
        if (r == 13 or r == 1) return error.access_denied; // EACCES / EPERM
        if (r == 8) return error.invalid_argument; // ENOEXEC
        return error.system_resources;
    }
    var c = Child{ .handle = pid as i64, .job = -1 };
    if (pipes[0][1] >= 0) c.stdin = File{ .handle = pipes[0][1] as i64 };
    if (pipes[1][0] >= 0) c.stdout = File{ .handle = pipes[1][0] as i64 };
    if (pipes[2][0] >= 0) c.stderr = File{ .handle = pipes[2][0] as i64 };
    // 交给 Child 的这几头由 Child 管理
    pipes[0][1] = -1;
    pipes[1][0] = -1;
    pipes[2][0] = -1;
    if (term != null) {
        c.stdin = term_in;
        c.stdout = term_out;
        c.terminal = term;
    }
    return c;
}

extern fn posix_spawnp(
    pid: *i32, file: [*:0]const u8, actions: *[10]u64, attr: *[42]u64, argv: [*]?[*:0]const u8, envp: ?[*]?[*:0]const u8
) i32;
extern fn usleep(us: u32) i32;
extern fn posix_spawn_file_actions_init(fa: *[10]u64) i32;
extern fn posix_spawn_file_actions_destroy(fa: *[10]u64) i32;
extern fn posix_spawn_file_actions_adddup2(fa: *[10]u64, fd: i32, newfd: i32) i32;
extern fn posix_spawn_file_actions_addopen(fa: *[10]u64, fd: i32, path: [*:0]const u8, flags: i32, mode: u32) i32;
extern fn posix_spawn_file_actions_addchdir_np(fa: *[10]u64, path: [*:0]const u8) i32;
extern fn posix_spawnattr_init(attr: *[42]u64) i32;
extern fn posix_spawnattr_destroy(attr: *[42]u64) i32;
extern fn posix_spawnattr_setflags(attr: *[42]u64, flags: i16) i32;
extern fn posix_spawnattr_setpgroup(attr: *[42]u64, pgroup: i32) i32;
extern fn waitpid(pid: i32, status: *i32, options: i32) i32;
extern fn kill(pid: i32, sig: i32) i32;
@link_name("_exit") extern fn sys_exit(code: i32) noreturn;
extern fn close(fd: i32) i32;
extern fn syscall(n: isize, ...) isize; // long syscall(long, ...)
extern fn poll(fds: *PollFd, n: usize, timeout: i32) i32; // nfds_t 是 unsigned long
extern fn chdir(path: [*:0]const u8) i32;
extern fn _NSGetExecutablePath(buf: [*]u8, size: *u32) i32;
extern fn realpath(path: [*]const u8, resolved: [*]u8) ?[*:0]const u8;
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: i32) i32;
extern fn unsetenv(name: [*:0]const u8) i32;
extern fn getenv(name: [*]const u8) ?[*:0]const u8;
extern fn getcwd(buf: [*]u8, size: usize) ?[*:0]const u8;
extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;
extern fn bs_rt_args(argc: *i32) ?[*][*:0]const u8;

pub fn os_child_id(c: *const Child) u32 {
    return c.handle as u32;
}

// ---------------------------------------------------------------- 伪终端（Command.terminal）

// 主端（我们这头）一个描述符复制成三份：写按键的、读输出的各归 Child 的 stdin / stdout，剩下一份换大小用。
// Linux 直接开 /dev/ptmx、用 ioctl 解锁和问编号（glibc 的 posix_openpt、ptsname 也是这么做的；这样不链 C 库的程序也能用）；
// macOS 经 C 库。
pub const Terminal = struct {
    fd: i32, // 主端

    pub fn resize(self: *Terminal, size: TermSize) void {
        var w = WinSize{ .rows = size.rows, .cols = size.cols };
        if (!posix.wasi) _ = ioctl(self.fd, set_size, &w);
    }

    // 子进程结束以后收掉（Child 的那两头归调的人关）
    pub fn end(self: *Terminal) void {
        _ = close(self.fd);
        mem.destroy(heap.gpa(), self);
    }
};

// 开一个；子进程那头的路径写进 name，由子进程自己打开（它先另起会话，打开的第一个终端就成了控制终端）
fn open_terminal(size: TermSize, name: *[128]u8) !*Terminal {
    if (posix.wasi) {
        return error.unsupported; // 没有进程，也没有终端
    } else {
        const flags = posix.o_rdwr | o_noctty;
        const fd = if (posix.darwin) posix_openpt(flags) else posix.open("/dev/ptmx", flags | posix.o_cloexec, 0);
        if (fd < 0) return error.system_resources;
        errdefer _ = close(fd);
        if (posix.darwin) {
            posix.set_cloexec(fd);
            if (grantpt(fd) != 0 or unlockpt(fd) != 0 or ptsname_r(fd, name, name.len) != 0)
                return error.system_resources;
        } else {
            var locked: i32 = 0;
            var n: u32 = 0;
            if (ioctl(fd, unlock, &locked) != 0 or ioctl(fd, get_number, &n) != 0) return error.system_resources;
            write_name(name, n);
        }
        const t = mem.create(heap.gpa(), Terminal);
        t.* = .{ .fd };
        t.resize(size);
        return t;
    }
}

// 主端的又一份（带 CLOEXEC）
fn terminal_end(t: *const Terminal) !File {
    const fd = if (posix.wasi) -1 as i32 else fcntl(t.fd, if (posix.darwin) 67 else 1030, 0); // F_DUPFD_CLOEXEC
    if (fd < 0) return error.system_resources;
    return File{ .handle = fd as i64 };
}

// /dev/pts/<编号>，以 0 结尾
fn write_name(name: *[128]u8, number: u32) void {
    const prefix = "/dev/pts/";
    mem.copy(name[0..prefix.len], prefix);
    var digits: [10]u8 = undefined;
    var k: usize = 0;
    var x = number;
    while (true) {
        digits[k] = '0' + #trunc(u8, x % 10);
        k += 1;
        x /= 10;
        if (x == 0) break;
    }
    for i in [0..k) { name[prefix.len + i] = digits[k - 1 - i]; }
    name[prefix.len + k] = 0;
}

const WinSize = struct { rows: u16, cols: u16, x_pixels: u16 = 0, y_pixels: u16 = 0 };

// MIPS、PowerPC 的 ioctl 号里表示方向的位和别的架构不一样，换大小的也另有一个号（同 macOS）
const other_way = builtin.arch == "mips64el" or builtin.arch == "powerpc64le";
const set_size: usize = if (posix.darwin or other_way) 0x80087467 else 0x5414; // TIOCSWINSZ
const unlock: usize = if (other_way) 0x80045431 else 0x40045431; // TIOCSPTLCK
const get_number: usize = if (other_way) 0x40045430 else 0x80045430; // TIOCGPTN
const o_noctty: i32 = if (posix.darwin) 0x20000 else if (posix.mips) 0x800 else 0x100;

extern fn posix_openpt(flags: i32) i32;
extern fn grantpt(fd: i32) i32;
extern fn unlockpt(fd: i32) i32;
extern fn ptsname_r(fd: i32, buf: *[128]u8, size: usize) i32;
extern fn ioctl(fd: i32, request: usize, ...) i32;
extern fn fcntl(fd: i32, cmd: i32, ...) i32;
