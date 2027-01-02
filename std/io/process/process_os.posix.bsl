// 子进程和本进程的系统部分（process.bsl 用）：Linux、macOS、安卓（Windows 的在 process_os.windows.bsl）

import builtin;
import std.core.mem;
import std.core.c.{span, dupe_z, free_z};
import std.heap;
import std.sys.posix;
import std.sys.signals;
import std.core.collections.{List, RawList};
import ..fs.{File, blocking, exists};

// ---------------------------------------------------------------- 接口：起、等、结束

// 起子进程（posix_spawn）；detached：自己一个会话
pub fn os_spawn(cmd: *const Command, overlapped: bool, detached: bool) !Child {
    _ = overlapped;
    return spawn_posix(cmd, detached);
}

// 后台进程起好以后：不 waitpid（它先退的话留个僵尸进程，等这个进程退了由 init 收）
pub fn os_release(c: *Child) void {
    _ = c;
}

pub fn os_try_collect(c: *Child) ?u32 {
    var status: i32 = 0;
    const r = waitpid(c.handle as i32, &status, 1); // WNOHANG
    if (r == 0) return null;
    return if (r < 0) 255 else exit_code(status); // 已经被收掉了之类
}

// 已经结束了的：收掉它。不写 WNOHANG：macOS 的 kqueue 说它退了的时候，有时还差一点点才收得掉
pub fn os_collect(c: *Child) u32 {
    var status: i32 = 0;
    while (waitpid(c.handle as i32, &status, 0) < 0) { if (posix.errno() != 4) return 255; } // EINTR 再来；别的：已经被收掉了之类
    return exit_code(status);
}

// 等它结束，先不收掉（WNOWAIT）：收是拿着锁收的，不然这边收掉、号给了别的程序，那边正好去结束它
pub fn os_wait_end(c: *Child) void {
    @align(8) var info: [128]u8 = undefined; // siginfo_t，内容不看
    while (true) {
        if (waitid(1, c.handle as u32, &info, 4 | (if (posix.darwin) 0x20 else 0x1000000)) < 0) { // P_PID，WEXITED | WNOWAIT
            if (posix.errno() != 4) return;
            continue;
        }
        // macOS 上停住的（SIGSTOP）也可能给（Go 为这个不用它等：golang/go#19314）：si_code 过了 CLD_DUMPED 的不是结束，歇一下再等
        if (!posix.darwin or mem.read(i32, info[8..12], .little) <= 3) return;
        posix.sleep_ns(10_000_000);
    }
}

// 整个进程组（它起的进程一起）；和这边共用终端的没有自己的组，只结束它自己
pub fn os_ask_to_stop(c: *const Child) bool {
    const sig = if (c.terminal != null) signals.hup else signals.term;
    return kill(-(c.handle as i32), sig) == 0 or kill(c.handle as i32, sig) == 0;
}

pub fn os_kill(c: *Child) void {
    if (kill(-(c.handle as i32), 9) != 0) _ = kill(c.handle as i32, 9); // SIGKILL
}

@link_name("exit") extern fn c_exit(code: i32) noreturn;

pub fn os_exit(code: u8) noreturn {
    c_exit(code as i32);
}

// 马上结束本进程：_exit 直接是系统调用，不跑 atexit、不冲 C 的缓冲
pub fn os_exit_now(code: u8) noreturn {
    sys_exit(code as i32);
}

// SIGINT、SIGTERM、SIGHUP 改由我们处理；被打断的系统调用接着做。起它的人说好不理的（nohup 的 SIGHUP）照旧不理
pub fn os_catch_stop() void {
    if (posix.wasi) return;
    for sig in [3]i32{ signals.int, signals.term, signals.hup } {
        const old = signals.on(sig, on_stop);
        if (old.ignored) signals.restore(sig, &old);
    }
}

// 前台的子进程跑着的时候：键盘来的信号（Ctrl+C、Ctrl+\）归它，这边只当没看见。装的是空的处理函数而不是“不理”：后者会传给子进程
pub const Front = struct {
    old: [2]signals.Old = .{ .{}, .{} },

    pub fn begin() Front {
        if (posix.wasi) return .{};
        return .{ .old = .{ signals.on(signals.int, on_key), signals.on(signals.quit, on_key) } };
    }

    // 这个进程被 kill -9 时它照跑：posix_spawn 说不了“跟着父进程走”
    pub fn tie(_: *const Front, _: *const Child) void {}

    pub fn end(self: *const Front) void {
        if (posix.wasi) return;
        signals.restore(signals.int, &self.old[0]);
        signals.restore(signals.quit, &self.old[1]);
    }
};

fn on_key(_: i32, _: *anyopaque, _: *anyopaque) void {}

fn on_stop(sig: i32, _: *anyopaque, _: *anyopaque) void {
    if (!note_stop()) os_exit_now((128 + sig) as u8); // 又来一次：马上结束，退出码同被信号结束的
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

pub fn os_id() u32 {
    return if (posix.wasi) 1 else getpid() as u32;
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

// TMPDIR（末尾的 / 去掉：macOS 的带着，接上名字就成了 //），没有时是 /tmp（安卓是 /data/local/tmp）
pub fn os_temp_dir(a: mem.Allocator) ![]u8 {
    if (try os_env_var(a, "TMPDIR")) |d| {
        defer mem.free(a, d);
        const bare = d.trim_end("/");
        if (d.len != 0) return mem.dupe(a, u8, if (bare.len == 0) "/" else bare);
    }
    if (posix.wasi and !exists(blocking(), "/tmp")) return mem.dupe(a, u8, "."); // 沙箱里只有给它的那个文件夹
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

// Windows 才有的那种环境表
pub fn os_env_block(a: mem.Allocator, changes: []const EnvVar, out: *RawList(u16)) !void {
    _ = a;
    _ = changes;
    _ = out;
    return error.unsupported;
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
    const given = if (cmd.line) |l| &[_][]const u8{ "sh", "-c", l } else cmd.argv; // process.shell 给的
    for arg in given {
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
    if (cmd.terminal != null) { // POSIX_SPAWN_SETSID | SETSIGDEF：自己一个会话、伪终端当控制终端；按键来的信号恢复成默认
        var set: [16]u64 = #zero([16]u64); // sigset_t（glibc、musl 是 128 字节）：第 n - 1 位是信号 n
        for n in terminal_signals { set[0] |= 1 as u64 << (n - 1) as u6; }
        _ = posix_spawnattr_setsigdefault(&attr, &set);
        _ = posix_spawnattr_setflags(&attr, 0x84);
    } else if (detached) { // 自己一个会话：后台的不跟终端
        _ = posix_spawnattr_setflags(&attr, if (posix.darwin) 0x400 else 0x80);
    } else if (cmd.own_group or !(cmd.stdin is .inherit) or !(cmd.stdout is .inherit) or isatty(0) == 0) { // 共用终端的留在同一个组里：不然一读终端就被停住（SIGTTIN），Ctrl+C 也到不了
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
    defer if (term) |t| t.let_go(); // 起完了：子进程自己开着了（没起成的也关掉）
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
        else .{ cmd.stdin, cmd.stdout, cmd.stderr.alone() };
    var moved: [3]i32 = .{ -1, -1, -1 };
    defer for fd in moved { if (fd >= 0) _ = close(fd); }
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
            .file => |f| {
                var fd = f.handle as i32;
                if (fd <= 2) { // 头三个号上的先抄一份到后面：挨个接的时候会被盖掉（stdout、stderr 换着接）
                    fd = posix.dup_cloexec(fd);
                    if (fd < 0) return error.closed;
                    moved[i] = fd;
                }
                if (posix_spawn_file_actions_adddup2(&actions, fd, i as i32) != 0) return error.out_of_memory;
            },
        }
    }
    if (cmd.terminal == null and cmd.stderr is .stdout and posix_spawn_file_actions_adddup2(&actions, 1, 2) != 0)
        return error.out_of_memory;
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
    const dir: ?[*:0]const u8 = if (cmd.cwd != null) dir_z.items.ptr as [*:0]const u8 else null;
    const args_ptr = if (sh_argv.items.len != 0) sh_argv.items.ptr else argv.items.ptr;
    var r = if (posix.darwin and term != null) fork_in_terminal(&pid, path, args_ptr, envp, dir, &term_name)
        else posix_spawnp(&pid, path, &actions, &attr, args_ptr, envp);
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
        if (r == 7) return error.args_too_long; // E2BIG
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

// macOS 的伪终端里起一个，给 errno（0 是起来了）。posix_spawn 先做文件动作、后另起会话（xnu 的 kern_exec.c）：子进程打开它那头时还不是
// 会话的头，拿不到控制终端，Ctrl+C、作业控制、/dev/tty 都没有。所以自己 fork（同 forkpty）；fork 和 exec 之间只调异步信号安全的
fn fork_in_terminal(
    pid: *i32, file: [*:0]const u8, argv: [*]?[*:0]const u8, envp: ?[*]?[*:0]const u8, dir: ?[*:0]const u8,
    tty: *[128]u8
) i32 {
    if (!posix.darwin) {
        return 45; // 别的系统用 posix_spawn
    } else {
        const search = getenv("PATH") ?? "/usr/bin:/bin".ptr as [*:0]const u8;
        var report: [2]i32 = .{ -1, -1 }; // exec 成了它自己关上（CLOEXEC），没成写回 errno
        if (posix.pipe_cloexec(&report) != 0) return posix.errno();
        const child = fork();
        if (child == 0) {
            _ = setsid();
            for n in terminal_signals { _ = signal(n as i32, 0); } // SIG_DFL
            const fd = posix.open(#ptr_from_int([*:0]const u8, #int_from_ptr(tty)), posix.o_rdwr, 0); // 会话的头打开的第一个终端
            if (fd >= 0) {
                for k in [0..3) { _ = dup2(fd, k as i32); }
                if (fd > 2) _ = close(fd);
                // 打开过 /dev/tty 的，退出时系统等它写的都被读走；不然没来得及读的就丢了（xnu 的 S_CTTYREF，同 pexpect、Ruby 的做法）
                const own = posix.open("/dev/tty", posix.o_rdwr, 0);
                if (own >= 0) _ = close(own);
            }
            if (fd >= 0 and (dir == null or chdir(dir) == 0)) {
                _NSGetEnviron().* = envp;
                _ = execvP(file, search, argv);
            }
            var why = posix.errno();
            _ = write_all_of(report[1], &why);
            sys_exit(127);
        }
        _ = close(report[1]);
        defer _ = close(report[0]);
        if (child < 0) return 35; // EAGAIN
        var why: i32 = 0;
        if (read_all_of(report[0], &why)) { // 没 exec 成：收掉它
            var status: i32 = 0;
            while (waitpid(child, &status, 0) < 0 and posix.errno() == 4) {}
            return if (why == 0) 35 else why;
        }
        pid.* = child;
        return 0;
    }
}

// 四个字节一次就写完、读完（管道的原子大小以内）；被信号打断的重来
fn write_all_of(fd: i32, v: *const i32) bool {
    while (true) {
        const n = write(fd, v, 4);
        if (n == 4) return true;
        if (n >= 0 or posix.errno() != 4) return false;
    }
}

fn read_all_of(fd: i32, v: *i32) bool {
    while (true) {
        const n = read(fd, v, 4);
        if (n == 4) return true;
        if (n >= 0 or posix.errno() != 4) return false;
    }
}

extern fn fork() i32;
extern fn signal(n: i32, handler: usize) usize;
extern fn setsid() i32;
extern fn dup2(fd: i32, to: i32) i32;
extern fn _NSGetEnviron() *?[*]?[*:0]const u8;
extern fn execvP(file: [*:0]const u8, search: [*:0]const u8, argv: [*]?[*:0]const u8) i32;
extern fn write(fd: i32, data: *const i32, n: usize) isize;
extern fn read(fd: i32, data: *i32, n: usize) isize;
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
extern fn posix_spawnattr_setsigdefault(attr: *[42]u64, set: *const [16]u64) i32;
extern fn isatty(fd: i32) i32;
extern fn posix_spawnattr_setpgroup(attr: *[42]u64, pgroup: i32) i32;
extern fn waitpid(pid: i32, status: *i32, options: i32) i32;
extern fn waitid(kind: i32, id: u32, info: *anyopaque, options: i32) i32;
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
extern fn getpid() i32;
extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;
extern fn bs_rt_args(argc: *i32) ?[*][*:0]const u8;

pub fn os_child_id(c: *const Child) u32 {
    return c.handle as u32;
}

// ---------------------------------------------------------------- 伪终端（Command.terminal）

// 主端（我们这头）一个描述符复制成三份：写按键的、读输出的各归 Child 的 stdin / stdout，剩下一份换大小用。
// Linux 直接开 /dev/ptmx、用 ioctl 解锁和问编号（glibc 的 posix_openpt、ptsname 也是这么做的；这样不链 C 库的程序也能用）；
// macOS 经 C 库，子进程自己 fork（fork_in_terminal）。
pub const Terminal = struct {
    fd: i32, // 主端
    held: i32 = -1, // macOS：子进程那头，起完以前替它开着

    fn let_go(self: *Terminal) void {
        if (self.held >= 0) _ = close(self.held);
        self.held = -1;
    }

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

// 终端里的程序靠它们收 Ctrl+C、Ctrl+\、关窗口：我们是从忽略着它们的环境里起的（nohup、别的程序的后台任务）时，忽略会一路继承下去，
// 里面按什么都没用——恢复成默认（同 alacritty）：HUP、INT、QUIT、PIPE、ALRM、TERM，编号哪个架构都一样
const terminal_signals = [_]u32{ 1, 2, 3, 13, 14, 15 };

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
        if (posix.darwin) { // 那头还没人打开过时设不了大小（ENOTTY，子进程看到的是 0 行 0 列）：先替它开着
            const path: [*:0]const u8 = #ptr_from_int([*:0]const u8, #int_from_ptr(name));
            t.held = posix.open(path, flags, 0);
            if (t.held >= 0) posix.set_cloexec(t.held);
        }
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
