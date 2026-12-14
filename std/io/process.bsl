//*
子进程（std.md 第 3.3 节）：起子进程（标准输入 / 输出 / 错误可以接管道、不要、或者跟着父进程）、等它结束、结束它和它起的整棵进程树；
run 起一个、两个管道一起读收齐输出、等它结束；run_with 还能限时（到时间连它起的进程一起结束）。

    var out = try io.process.run(fs, a, .{ .argv = &.{ "git", "status", "--short" } });
    defer out.deinit(a);
    if (out.code != 0) io.eprint($"git: {out.stderr}");

Windows：参数按 MSVC 的规矩拼成一行交给 CreateProcessW；子进程只继承给它的那三个句柄（PROC_THREAD_ATTRIBUTE_HANDLE_LIST，
不会把父进程别的可继承句柄漏过去）；每个子进程放进一个作业对象，kill 用 TerminateJobObject 连孙进程一起结束；
管道是命名管道（父进程这头在事件版里是 overlapped、接完成端口，子进程那头是普通的）。
Linux、macOS：posix_spawnp（argv[0] 按 PATH 找），子进程自己一个进程组，kill 时整组 SIGKILL；管道带 CLOEXEC（posix.pipe_cloexec）。
等结束：阻塞版 WaitForSingleObject / waitpid；事件版 Windows 用 RegisterWaitForSingleObject（线程池的回调把完成包投进完成端口），
Linux 用 pidfd + io_uring 的 POLL_ADD（pidfd 开不了时退回 waitpid）。
后台进程（spawn_detached，常驻的服务用）：不进作业、不跟着父进程的控制台 / 终端，父进程不等它。
边界（自己定的）：等结束不响应取消（要停先 kill 再 wait）；退出码 Linux 上被信号结束的是 128 + 信号号（同 shell）；
环境变量跟着父进程（要给子进程别的先 set_env；还没做：终端、信号）；wait 先关掉 stdin 的管道（不然读标准输入的子进程一直等）。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.heap;
import std.core.time;
import std.sys.posix;
import std.core.collections.{List};

// 子进程的一个标准流：跟着父进程、接一个管道（Child 里拿到父进程这头）、不要（接到空设备）
pub const Stdio = enum { inherit, pipe, ignore };

pub const Command = struct {
    argv: []const []const u8, // argv[0] 是程序，没有路径时按 PATH 找
    // 要起的程序，给了时 argv[0] 只是交给它的名字（同 Python 的 executable）：比如程序用绝对路径找、argv[0] 写成相对 cwd 的，
    // 程序拿 argv[0] 重起自己时（libFuzzer 的 -merge）不带空格。Windows 上相对路径按父进程的当前目录算
    program: ?[]const u8 = null,
    cwd: ?[]const u8 = null, // 子进程的当前目录；空是跟着父进程
    stdin: Stdio = .inherit,
    stdout: Stdio = .inherit,
    stderr: Stdio = .inherit,
};

// not_found：程序或者 cwd 找不到；invalid_argument：argv 是空的、参数里有 0 字节
pub const ProcessError = error{ not_found, access_denied, invalid_argument, system_resources, out_of_memory };

// 起来的子进程：wait 或者 kill + wait 收尾（不 wait 的话句柄 / 僵尸进程留着）
pub const Child = struct {
    handle: i64, // Windows：进程句柄；Linux：pid
    job: i64, // Windows：作业对象；Linux：不用
    stdin: ?File = null, // 接了管道的：父进程这头
    stdout: ?File = null,
    stderr: ?File = null,

    // 等它结束，返回退出码；先关掉 stdin 的管道；stdout / stderr 的管道要自己关（读完以后）
    pub fn wait(self: *Child, io: Io) u32 {
        if (self.stdin) |f| {
            io.close(f);
            self.stdin = null;
        }
        return io.process_wait(self);
    }

    // 能 await 的 wait（任务里用；先关掉 stdin 的管道）
    pub fn wait_op(self: *Child, io: Io) Pending(u32) {
        if (self.stdin) |f| {
            io.close(f);
            self.stdin = null;
        }
        return pending(io, u32, .{ .process_wait = self });
    }

    // 不等：结束了给退出码（句柄收掉了，之后不再 wait），还在跑是 null（同 Rust 的 try_wait）；stdin 的管道照旧归调用方
    pub fn try_wait(self: *Child) ?u32 {
        if (builtin.os == .windows) {
            if (WaitForSingleObject(#ptr_from_int(*anyopaque, self.handle as usize), 0) != 0) return null;
            return finish_windows(self);
        } else {
            var status: i32 = 0;
            const r = waitpid(self.handle as i32, &status, 1); // WNOHANG
            if (r == 0) return null;
            if (r < 0) return 255; // 已经被收掉了之类
            return exit_code(status);
        }
    }

    // 结束它和它起的进程（不等：之后还要 wait 收尾）
    pub fn kill(self: *Child, io: Io) void {
        io.process_kill(self);
    }
};

// 起一个子进程
pub fn spawn(io: Io, cmd: Command) ProcessError!Child {
    return io.process_spawn(&cmd);
}

// 起一个后台进程，不等它（常驻的服务：句柄当场放掉，父进程退了它照跑）。Windows：不进作业、能脱离父进程所在的作业就脱离，
// 自己一个隐藏的控制台（CREATE_NO_WINDOW：它再起的控制台程序也不弹窗）、自己一个进程组；POSIX：自己一个会话（关终端的 SIGHUP、Ctrl+C 都到不了）。
// 标准流一般给 .ignore（跟着父进程的话，父进程的管道要等它也退了才关）
pub fn spawn_detached(cmd: Command) ProcessError!void {
    if (cmd.argv.len == 0) return error.invalid_argument;
    if (builtin.os == .windows) {
        const c = try spawn_windows(&cmd, false, true);
        _ = CloseHandle(#ptr_from_int(*anyopaque, c.handle as usize));
    } else {
        _ = try spawn_posix(&cmd, true); // 不 waitpid：它先退的话留个僵尸进程，等这个进程退了由 init 收
    }
}

// run 的结果：标准输出、标准错误（从给 run 的分配器分配）和退出码
pub const Output = struct {
    stdout: []u8,
    stderr: []u8,
    code: u32,
    timed_out: bool = false, // run_with 限的时间到了、是我们结束的它（code 是被结束的退出码）

    pub fn deinit(self: *Output, a: mem.Allocator) void {
        mem.free(a, self.stdout);
        mem.free(a, self.stderr);
    }
};

// 起一个子进程、收齐它的标准输出和标准错误（两个管道一起读：一个满了不会卡住另一个）、等它结束
pub fn run(io: Io, a: mem.Allocator, cmd: Command) ProcessError!Output {
    return run_with(io, a, cmd, .{});
}

pub const RunOptions = struct {
    // 到时间还没结束：连它起的进程一起结束（Output.timed_out）；null 是一直等
    timeout: ?time.Duration = null,
};

// 同 run，多几个选项。限时是一个看门的任务：不收掉子进程地等它结束（经 run_blocking，事件版不占事件循环），
// 早结束就马上回来、到时间就 kill（管道随之关掉，读的那两个读完回来）
pub fn run_with(io: Io, a: mem.Allocator, cmd: Command, opts: RunOptions) ProcessError!Output {
    var c = cmd;
    c.stdout = .pipe;
    c.stderr = .pipe;
    var child = try spawn(io, c);
    var watch = Watch.open(&child); // Linux 趁还没人收掉它先开 pidfd
    defer watch.deinit();
    var timed_out = false;
    // 两个管道同时读（阻塞版里 stderr 在另一个线程上）：读的时候用线程安全的 gpa，读完在这个线程上拷进 a——
    // a 可以是 Arena 这类不能几个线程同时用的（2026-12-12 用例的流水线踩过：两个线程同时从一个 Arena 要内存，stdout 被 stderr 盖掉）
    const scratch = heap.gpa();
    var err_buf: List(u8) = .{};
    defer err_buf.deinit(scratch);
    var err_failed = false;
    var g = Group.init(io, a);
    if (opts.timeout) |d| g.spawn(watchdog, .{ io, &child, &watch, d, &timed_out }) catch {}; // 起不了就不限时
    var out_buf: List(u8) = .{};
    defer out_buf.deinit(scratch);
    var out_failed = false;
    g.spawn(drain, .{ io, scratch, child.stderr.?, &err_buf, &err_failed }) catch {
        drain(io, scratch, child.stderr.?, &err_buf, &err_failed); // 起不了并发的：先读完 stderr（输出很多时可能卡住，极少）
    };
    drain(io, scratch, child.stdout.?, &out_buf, &out_failed);
    g.wait();
    io.close(child.stdout.?);
    io.close(child.stderr.?);
    child.stdout = null;
    child.stderr = null;
    const code = child.wait(io);
    if (out_failed or err_failed) return error.out_of_memory;
    const out = mem.dupe(a, u8, out_buf.items) catch return error.out_of_memory;
    errdefer mem.free(a, out);
    const err = mem.dupe(a, u8, err_buf.items) catch return error.out_of_memory;
    return .{ .stdout = out, .stderr = err, .code, .timed_out };
}

fn watchdog(io: Io, child: *Child, w: *const Watch, d: time.Duration, timed_out: *bool) void {
    const ms = d.ms();
    if (run_blocking(io, Watch.exited_within, .{ w, child as *const Child, if (ms > 0x7fffffff) 0x7fffffff else ms as u32 })) return;
    timed_out.* = true;
    child.kill(io);
}

// 不收掉子进程、限时等它结束：Windows 等进程句柄，Linux 等 pidfd 可读（开不了 pidfd 的旧内核不限时）
const Watch = struct {
    pidfd: i32 = -1,

    fn open(c: *const Child) Watch {
        if (builtin.os == .windows) {
            return .{};
        } else {
            return .{ .pidfd = syscall(434, c.handle as i32, 0 as u32) as i32 }; // pidfd_open（5.3 以后）
        }
    }

    fn deinit(self: *Watch) void {
        if (self.pidfd >= 0) _ = close(self.pidfd);
    }

    // 在 ms 毫秒里结束了是 true
    fn exited_within(self: *const Watch, c: *const Child, ms: u32) bool {
        if (builtin.os == .windows) {
            return WaitForSingleObject(#ptr_from_int(*anyopaque, c.handle as usize), ms) == 0;
        } else {
            if (self.pidfd < 0) return true;
            var p = PollFd{ .fd = self.pidfd, .events = 1, .revents = 0 }; // POLLIN：进程结束时可读
            while (true) {
                const r = poll(&p, 1, ms as i32);
                if (r >= 0) return r > 0;
                if (errno() != 4) return true; // 不是 EINTR：等不了，当它结束了
            }
        }
    }
};

const PollFd = struct {
    fd: i32,
    events: i16,
    revents: i16,
};

// 读到管道的另一头关掉；要不到内存时 failed，接着读完扔掉（子进程不会因为管道满了卡住）
fn drain(io: Io, a: mem.Allocator, f: File, into: *List(u8), failed: *bool) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = f.read(io, &buf) catch return;
        if (n == 0) return;
        if (!failed.*) into.append_slice(a, buf[0..n]) catch {
            failed.* = true;
        };
    }
}

// ---------------------------------------------------------------- 两个版本共用：起进程、阻塞地等、结束

// 起子进程；overlapped：Windows 上父进程这头的管道是 overlapped 的（事件版接完成端口）
pub fn spawn_child(cmd: *const Command, overlapped: bool) ProcessError!Child {
    if (cmd.argv.len == 0) return error.invalid_argument;
    if (builtin.os == .windows) {
        return spawn_windows(cmd, overlapped, false);
    } else {
        return spawn_posix(cmd, false);
    }
}

// 阻塞地等子进程结束、收掉它的句柄，返回退出码
pub fn wait_blocking(c: *Child) u32 {
    if (builtin.os == .windows) {
        const h = #ptr_from_int(*anyopaque, c.handle as usize);
        _ = WaitForSingleObject(h, 0xFFFFFFFF);
        return finish_windows(c);
    } else {
        var status: i32 = 0;
        while (waitpid(c.handle as i32, &status, 0) < 0) {
            if (errno() != 4) return 255; // 不是 EINTR：已经被收掉了之类
        }
        return exit_code(status);
    }
}

// 结束子进程和它起的进程（Windows：整个作业；Linux：整个进程组）
pub fn kill_child(c: *Child) void {
    if (builtin.os == .windows) {
        _ = TerminateJobObject(#ptr_from_int(*anyopaque, c.job as usize), 1);
    } else {
        _ = kill(-(c.handle as i32), 9); // SIGKILL 发给整组
    }
}

// Windows：子进程已经结束了，拿退出码、关掉进程和作业的句柄
pub fn finish_windows(c: *Child) u32 {
    const h = #ptr_from_int(*anyopaque, c.handle as usize);
    var code: u32 = 255;
    _ = GetExitCodeProcess(h, &code);
    _ = CloseHandle(h);
    _ = CloseHandle(#ptr_from_int(*anyopaque, c.job as usize));
    return code;
}

// Linux：waitpid 的状态 → 退出码（被信号结束的是 128 + 信号号）
pub fn exit_code(status: i32) u32 {
    if ((status & 0x7f) == 0) return ((status >> 8) & 0xff) as u32;
    return 128 + ((status & 0x7f) as u32);
}

// ---------------------------------------------------------------- Windows

const StartupInfo = struct { // STARTUPINFOEXW
    cb: u32,
    reserved: ?*anyopaque,
    desktop: ?*anyopaque,
    title: ?*anyopaque,
    x: u32,
    y: u32,
    x_size: u32,
    y_size: u32,
    x_chars: u32,
    y_chars: u32,
    fill: u32,
    flags: u32,
    show_window: u16,
    reserved2_len: u16,
    reserved2: ?*anyopaque,
    std_input: ?*anyopaque,
    std_output: ?*anyopaque,
    std_error: ?*anyopaque,
    attributes: ?[*]u8, // lpAttributeList
};

const ProcessInfo = struct { process: ?*anyopaque, thread: ?*anyopaque, pid: u32, tid: u32 };
const SecurityAttributes = struct { len: u32, descriptor: ?*anyopaque, inherit: i32 };

var pipe_serial: u32 = 0;

// 一个标准流的两头：child 给子进程（可继承），parent 是父进程这头（管道才有）
const Ends = struct { child: ?*anyopaque, parent: ?*anyopaque };

fn spawn_windows(cmd: *const Command, overlapped: bool, detached: bool) ProcessError!Child {
    const a = heap.gpa();
    var line: List(u16) = .{};
    defer line.deinit(a);
    try command_line(a, cmd.argv, &line);
    var dir_w: List(u16) = .{};
    defer dir_w.deinit(a);
    if (cmd.cwd) |d| try append_wide(a, d, &dir_w, true);
    var app_w: List(u16) = .{};
    defer app_w.deinit(a);
    if (cmd.program) |p| try append_wide(a, p, &app_w, true);
    var ends: [3]Ends = .{ .{ .child = null, .parent = null }, .{ .child = null, .parent = null }, .{ .child = null, .parent = null } };
    defer for (0..3) |i| {
        if (ends[i].child) |h| _ = CloseHandle(h); // 子进程那头：起完（或者失败）都不要了
    };
    errdefer for (0..3) |i| {
        if (ends[i].parent) |h| _ = CloseHandle(h);
    };
    const modes = [3]Stdio{ cmd.stdin, cmd.stdout, cmd.stderr };
    for (0..3) |i| ends[i] = try std_end(modes[i], i, overlapped);
    // 只让子进程继承这几个句柄
    var handles: [3]?*anyopaque = .{ null, null, null };
    var count: usize = 0;
    for (0..3) |i| {
        if (ends[i].child) |h| {
            handles[count] = h;
            count += 1;
        }
    }
    var attr_size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
    const attrs = mem.alloc(a, u8, attr_size) catch return error.out_of_memory;
    defer mem.free(a, attrs);
    if (InitializeProcThreadAttributeList(attrs.ptr, 1, 0, &attr_size) == 0) return error.system_resources;
    defer DeleteProcThreadAttributeList(attrs.ptr);
    if (count > 0 and UpdateProcThreadAttribute(attrs.ptr, 0, 0x20002, &handles, count * 8, null, null) == 0) return error.system_resources; // PROC_THREAD_ATTRIBUTE_HANDLE_LIST
    var si = #zero(StartupInfo);
    si.cb = #size_of(StartupInfo) as u32;
    si.flags = 0x100; // STARTF_USESTDHANDLES
    si.std_input = ends[0].child;
    si.std_output = ends[1].child;
    si.std_error = ends[2].child;
    si.attributes = attrs.ptr;
    var pi = #zero(ProcessInfo);
    // 先挂起：放进作业以后再跑（不然它起的进程可能来不及进作业）。后台进程不进作业：CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP，
    // 加 CREATE_BREAKAWAY_FROM_JOB 脱离父进程所在的作业（作业不许时拒绝访问：不脱离再起一次）
    const base: u32 = 0x80000 | 0x400; // EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT
    var flags: u32 = if (detached) base | 0x08000000 | 0x200 | 0x01000000 else base | 0x4; // 后一个加 CREATE_SUSPENDED
    const dir: ?[*]const u16 = if (cmd.cwd != null) dir_w.items.ptr else null;
    const app: ?[*]const u16 = if (cmd.program != null) app_w.items.ptr else null;
    var ok = CreateProcessW(app, line.items.ptr, null, null, if (count > 0) 1 else 0, flags, null, dir, &si, &pi);
    if (ok == 0 and detached and GetLastError() == 5) {
        flags &= ~(0x01000000 as u32);
        ok = CreateProcessW(app, line.items.ptr, null, null, if (count > 0) 1 else 0, flags, null, dir, &si, &pi);
    }
    if (ok == 0) {
        const e = GetLastError();
        if (e == 2 or e == 3 or e == 267) return error.not_found; // FILE_NOT_FOUND / PATH_NOT_FOUND / DIRECTORY
        if (e == 5) return error.access_denied;
        if (e == 87 or e == 193) return error.invalid_argument; // INVALID_PARAMETER / BAD_EXE_FORMAT
        return error.system_resources;
    }
    if (detached) {
        _ = CloseHandle(pi.thread);
        return Child{ .handle = #int_from_ptr(pi.process.?) as i64, .job = -1 };
    }
    const job = CreateJobObjectW(null, null);
    if (job == null or AssignProcessToJobObject(job, pi.process) == 0) {
        _ = TerminateProcess(pi.process, 1);
        _ = CloseHandle(pi.thread);
        _ = CloseHandle(pi.process);
        if (job) |j| _ = CloseHandle(j);
        return error.system_resources;
    }
    _ = ResumeThread(pi.thread);
    _ = CloseHandle(pi.thread);
    var c = Child{ .handle = #int_from_ptr(pi.process.?) as i64, .job = #int_from_ptr(job.?) as i64 };
    if (ends[0].parent) |h| c.stdin = File{ .handle = #int_from_ptr(h) as i64 };
    if (ends[1].parent) |h| c.stdout = File{ .handle = #int_from_ptr(h) as i64 };
    if (ends[2].parent) |h| c.stderr = File{ .handle = #int_from_ptr(h) as i64 };
    return c;
}

// 空的、INVALID_HANDLE_VALUE 都算没有
fn no_handle(h: ?*anyopaque) bool {
    const p = h orelse return true;
    return #int_from_ptr(p) == ~(0 as usize);
}

// 第 which 个标准流（0 是 stdin）给子进程的那头：跟着父进程的复制一份可继承的，不要的开 NUL，管道建一对
fn std_end(mode: Stdio, which: usize, overlapped: bool) ProcessError!Ends {
    var sa = SecurityAttributes{ .len = #size_of(SecurityAttributes) as u32, .descriptor = null, .inherit = 1 };
    const input = which == 0;
    switch (mode) {
        .inherit => {
            const mine = GetStdHandle(if (which == 0) 0xFFFFFFF6 else if (which == 1) 0xFFFFFFF5 else 0xFFFFFFF4); // STD_INPUT / OUTPUT / ERROR_HANDLE
            if (no_handle(mine)) return .{ .child = null, .parent = null };
            var dup: ?*anyopaque = null;
            const me = GetCurrentProcess();
            if (DuplicateHandle(me, mine, me, &dup, 0, 1, 2) == 0) return .{ .child = null, .parent = null }; // DUPLICATE_SAME_ACCESS；复制不了（不是真句柄）就不给
            return .{ .child = dup, .parent = null };
        },
        .ignore => {
            const nul = [_]u16{ 'N', 'U', 'L', 0 };
            const h = CreateFileW(&nul, if (input) 0x80000000 else 0x40000000, 3, &sa, 3, 0, null); // GENERIC_READ / WRITE，共享读写，OPEN_EXISTING
            if (no_handle(h)) return error.system_resources;
            return .{ .child = h, .parent = null };
        },
        .pipe => {
            // \\.\pipe\basalt-<pid>-<序号>：父进程这头建命名管道，子进程那头按名字打开
            var name: [64]u16 = undefined;
            pipe_name(&name);
            var open_mode: u32 = if (input) 0x2 else 0x1; // 父进程写给子进程的 stdin：PIPE_ACCESS_OUTBOUND；读子进程的输出：INBOUND
            open_mode |= 0x80000; // FILE_FLAG_FIRST_PIPE_INSTANCE
            if (overlapped) open_mode |= 0x40000000; // FILE_FLAG_OVERLAPPED
            const parent = CreateNamedPipeW(&name, open_mode, 0, 1, 65536, 65536, 0, null); // PIPE_TYPE_BYTE | PIPE_WAIT
            if (no_handle(parent)) return error.system_resources;
            const child = CreateFileW(&name, if (input) 0x80000000 else 0x40000000, 0, &sa, 3, 0, null);
            if (no_handle(child)) {
                _ = CloseHandle(parent);
                return error.system_resources;
            }
            return .{ .child, .parent };
        },
    }
}

// \\.\pipe\basalt-<pid>-<序号>，以 0 结尾
fn pipe_name(buf: *[64]u16) void {
    const prefix = "\\\\.\\pipe\\basalt-";
    var n: usize = 0;
    for (prefix) |ch| {
        buf[n] = ch;
        n += 1;
    }
    n = put_number(buf, n, GetCurrentProcessId() as u64);
    buf[n] = '-';
    n += 1;
    n = put_number(buf, n, #atomic_rmw(&pipe_serial, .add, 1, .relaxed) as u64);
    buf[n] = 0;
}

fn put_number(buf: *[64]u16, at: usize, v: u64) usize {
    var digits: [20]u16 = undefined;
    var k: usize = 0;
    var x = v;
    while (true) {
        digits[k] = '0' + #trunc(u16, x % 10);
        k += 1;
        x /= 10;
        if (x == 0) break;
    }
    var n = at;
    while (k > 0) {
        k -= 1;
        buf[n] = digits[k];
        n += 1;
    }
    return n;
}

// argv 按 MSVC 运行时（CommandLineToArgvW）的规矩拼成一行：有空白、引号或者是空的参数加引号；
// 引号前的反斜杠加倍再转义引号，结尾引号前的反斜杠加倍
fn command_line(a: mem.Allocator, argv: []const []const u8, out: *List(u16)) ProcessError!void {
    var arg8: List(u8) = .{};
    defer arg8.deinit(a);
    for (argv, 0..) |arg, i| {
        for (arg) |ch| if (ch == 0) return error.invalid_argument;
        if (i > 0) arg8.push(a, ' ') catch return error.out_of_memory;
        var plain = arg.len > 0;
        for (arg) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == 0x0b or ch == '"') plain = false;
        }
        if (plain) {
            arg8.append_slice(a, arg) catch return error.out_of_memory;
            continue;
        }
        arg8.push(a, '"') catch return error.out_of_memory;
        var slashes: usize = 0;
        for (arg) |ch| {
            if (ch == '\\') {
                slashes += 1;
                continue;
            }
            const times = if (ch == '"') slashes * 2 + 1 else slashes;
            for (0..times) |_| arg8.push(a, '\\') catch return error.out_of_memory;
            slashes = 0;
            arg8.push(a, ch) catch return error.out_of_memory;
        }
        for (0 .. slashes * 2) |_| arg8.push(a, '\\') catch return error.out_of_memory;
        arg8.push(a, '"') catch return error.out_of_memory;
    }
    try append_wide(a, arg8.items, out, true);
}

// UTF-8 → UTF-16 接到 out 后面（zero：再接一个 0）
fn append_wide(a: mem.Allocator, s: []const u8, out: *List(u16), zero: bool) ProcessError!void {
    if (s.len > 0) {
        const n = MultiByteToWideChar(65001, 8, s.ptr, s.len as i32, null, 0);
        if (n <= 0) return error.invalid_argument;
        const tmp = mem.alloc(a, u16, n as usize) catch return error.out_of_memory;
        defer mem.free(a, tmp);
        _ = MultiByteToWideChar(65001, 8, s.ptr, s.len as i32, tmp.ptr, n);
        out.append_slice(a, tmp) catch return error.out_of_memory;
    }
    if (zero) out.push(a, 0) catch return error.out_of_memory;
}

extern fn CreateProcessW(app: ?[*]const u16, line: [*]u16, psa: ?*anyopaque, tsa: ?*anyopaque, inherit: i32, flags: u32, env: ?*anyopaque, cwd: ?[*]const u16, si: *StartupInfo, pi: *ProcessInfo) i32;
extern fn InitializeProcThreadAttributeList(list: ?[*]u8, count: u32, flags: u32, size: *usize) i32;
extern fn UpdateProcThreadAttribute(list: [*]u8, flags: u32, attr: usize, value: *[3]?*anyopaque, size: usize, prev: ?*anyopaque, ret: ?*anyopaque) i32;
extern fn DeleteProcThreadAttributeList(list: [*]u8) void;
extern fn CreateJobObjectW(sa: ?*anyopaque, name: ?[*]const u16) ?*anyopaque;
extern fn AssignProcessToJobObject(job: ?*anyopaque, process: ?*anyopaque) i32;
extern fn TerminateJobObject(job: ?*anyopaque, code: u32) i32;
extern fn TerminateProcess(process: ?*anyopaque, code: u32) i32;
extern fn ResumeThread(thread: ?*anyopaque) u32;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn GetExitCodeProcess(h: ?*anyopaque, code: *u32) i32;
extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn GetCurrentProcess() ?*anyopaque;
extern fn GetCurrentProcessId() u32;
extern fn DuplicateHandle(src_process: ?*anyopaque, src: ?*anyopaque, dst_process: ?*anyopaque, dst: *?*anyopaque, access: u32, inherit: i32, options: u32) i32;
extern fn CreateNamedPipeW(name: [*]const u16, open_mode: u32, pipe_mode: u32, instances: u32, out_size: u32, in_size: u32, timeout: u32, sa: ?*SecurityAttributes) ?*anyopaque;
extern fn CreateFileW(name: [*]const u16, access: u32, share: u32, sa: ?*SecurityAttributes, disposition: u32, flags: u32, template: ?*anyopaque) ?*anyopaque;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetLastError() u32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: ?[*]u16, cap: i32) i32;

// ---------------------------------------------------------------- Linux

extern fn bs_environ() ?[*]?[*:0]const u8; // C 的 environ（Windows 上是 null）

fn spawn_posix(cmd: *const Command, detached: bool) ProcessError!Child {
    const a = heap.gpa();
    // argv：以 0 结尾的副本，再一个以 null 结尾的指针表
    var strings: List(u8) = .{};
    defer strings.deinit(a);
    var offsets: List(usize) = .{};
    defer offsets.deinit(a);
    for (cmd.argv) |arg| {
        for (arg) |ch| if (ch == 0) return error.invalid_argument;
        offsets.push(a, strings.items.len) catch return error.out_of_memory;
        strings.append_slice(a, arg) catch return error.out_of_memory;
        strings.push(a, 0) catch return error.out_of_memory;
    }
    var argv: List(?[*:0]const u8) = .{};
    defer argv.deinit(a);
    for (offsets.items) |off| argv.push(a, (strings.items.ptr + off) as [*:0]const u8) catch return error.out_of_memory;
    argv.push(a, null) catch return error.out_of_memory;
    var dir_z: List(u8) = .{};
    defer dir_z.deinit(a);
    if (cmd.cwd) |d| {
        for (d) |ch| if (ch == 0) return error.invalid_argument;
        dir_z.append_slice(a, d) catch return error.out_of_memory;
        dir_z.push(a, 0) catch return error.out_of_memory;
    }
    var prog_z: List(u8) = .{};
    defer prog_z.deinit(a);
    if (cmd.program) |p| {
        for (p) |ch| if (ch == 0) return error.invalid_argument;
        prog_z.append_slice(a, p) catch return error.out_of_memory;
        prog_z.push(a, 0) catch return error.out_of_memory;
    }

    var actions: [10]u64 = undefined; // posix_spawn_file_actions_t（glibc 上 80 字节）
    var attr: [42]u64 = undefined; // posix_spawnattr_t（336 字节）
    if (posix_spawn_file_actions_init(&actions) != 0) return error.out_of_memory;
    defer _ = posix_spawn_file_actions_destroy(&actions);
    if (posix_spawnattr_init(&attr) != 0) return error.out_of_memory;
    defer _ = posix_spawnattr_destroy(&attr);
    if (detached) {
        _ = posix_spawnattr_setflags(&attr, if (posix.darwin) 0x400 else 0x80); // POSIX_SPAWN_SETSID：自己一个会话（不跟终端）
    } else {
        _ = posix_spawnattr_setflags(&attr, 2); // POSIX_SPAWN_SETPGROUP
        _ = posix_spawnattr_setpgroup(&attr, 0); // 自己一个进程组（kill 整组）
    }

    var pipes: [3][2]i32 = .{ .{ -1, -1 }, .{ -1, -1 }, .{ -1, -1 } };
    defer for (0..3) |i| {
        // 子进程那头起完就不要了（父进程这头交给 Child；失败时下面的 errdefer 关）
        const child_end = if (i == 0) pipes[i][0] else pipes[i][1];
        if (child_end >= 0) _ = close(child_end);
    };
    errdefer for (0..3) |i| {
        const parent_end = if (i == 0) pipes[i][1] else pipes[i][0];
        if (parent_end >= 0) _ = close(parent_end);
    };
    const modes = [3]Stdio{ cmd.stdin, cmd.stdout, cmd.stderr };
    const dev_null = "/dev/null";
    for (0..3) |i| {
        switch (modes[i]) {
            .inherit => {},
            .ignore => {
                if (posix_spawn_file_actions_addopen(&actions, i as i32, dev_null.ptr as [*:0]const u8, if (i == 0) 0 else 1, 0) != 0) return error.out_of_memory; // O_RDONLY / O_WRONLY
            },
            .pipe => {
                if (posix.pipe_cloexec(&pipes[i]) != 0) return error.system_resources; // CLOEXEC：父进程这头不会漏给子进程
                const child_end = if (i == 0) pipes[i][0] else pipes[i][1];
                if (posix_spawn_file_actions_adddup2(&actions, child_end, i as i32) != 0) return error.out_of_memory;
            },
        }
    }
    var path = if (cmd.program != null) prog_z.items.ptr as [*:0]const u8 else argv.items[0].?;
    var sh_argv: List(?[*:0]const u8) = .{}; // 安卓换目录时经 sh 起的那份
    defer sh_argv.deinit(a);
    if (cmd.cwd != null) {
        if (posix.bionic) {
            // Bionic 的 posix_spawn_file_actions_addchdir_np 要 API 34：经 sh 换目录再 exec（$0 是目录，"$@" 是程序和它的参数）
            sh_argv.append_slice(a, &.{ "sh", "-c", "cd -- \"$0\" && exec \"$@\"", dir_z.items.ptr as [*:0]const u8, path }) catch return error.out_of_memory;
            sh_argv.append_slice(a, argv.items[1..]) catch return error.out_of_memory; // argv 的末尾是 null
            path = "/system/bin/sh";
        } else if (posix_spawn_file_actions_addchdir_np(&actions, dir_z.items.ptr as [*:0]const u8) != 0) {
            return error.out_of_memory;
        }
    }
    var pid: i32 = 0;
    const args_ptr = if (sh_argv.items.len != 0) sh_argv.items.ptr else argv.items.ptr;
    var r = posix_spawnp(&pid, path, &actions, &attr, args_ptr, bs_environ());
    // ETXTBSY：刚写完的可执行文件还有人持着写的句柄——这个进程里别的线程正在起的子进程（fork 和 exec 之间）复制了写它的那个句柄，
    // exec 时才关（CLOEXEC 也一样）。编译器在进程内链接、几个用例同时跑时碰得上（同 Go 的 #22315）：稍等再试，累计不到一秒
    var tries: u32 = 0;
    while (r == 26 and tries < 20) : (tries += 1) {
        _ = usleep(5000 * (tries + 1));
        r = posix_spawnp(&pid, path, &actions, &attr, args_ptr, bs_environ());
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
    // 交给 Child 的这几头不再归上面的 errdefer 管
    pipes[0][1] = -1;
    pipes[1][0] = -1;
    pipes[2][0] = -1;
    return c;
}

extern fn posix_spawnp(pid: *i32, file: [*:0]const u8, actions: *[10]u64, attr: *[42]u64, argv: [*]?[*:0]const u8, envp: ?[*]?[*:0]const u8) i32;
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
extern fn close(fd: i32) i32;
extern fn syscall(n: isize, ...) isize; // long syscall(long, ...)
extern fn poll(fds: *PollFd, n: usize, timeout: i32) i32; // nfds_t 是 unsigned long

// ---------------------------------------------------------------- 本进程

// 命令行参数（args.list[0] 是程序）：都在一块内存里，用完 deinit
pub const Args = struct {
    list: [][]const u8,
    bytes: []u8,

    pub fn deinit(self: *Args, a: mem.Allocator) void {
        mem.free(a, self.list);
        mem.free(a, self.bytes);
    }
};

// 这个进程的命令行参数（UTF-8）。Windows 把 GetCommandLineW 按 MSVC 运行时的规矩分开（和 spawn 拼的正好反过来；
// 不用 CommandLineToArgvW：它在 shell32 里，链接了每个程序启动时都要载）；Linux 是 main 拿到的 argv
pub fn args(a: mem.Allocator) mem.Error!Args {
    if (builtin.os == .windows) {
        const w = GetCommandLineW();
        var n: usize = 0;
        while (w[n] != 0) n += 1;
        const len = WideCharToMultiByte(65001, 0, w, n as i32, null, 0, null, null);
        const line = try mem.alloc(a, u8, len as usize);
        defer mem.free(a, line);
        _ = WideCharToMultiByte(65001, 0, w, n as i32, line.ptr, len, null, null);
        return split_command_line(a, line);
    } else {
        var argc: i32 = 0;
        const argv = bs_rt_args(&argc);
        var total: usize = 0;
        for (0 .. argc as usize) |i| total += c_len(argv[i]);
        const bytes = try mem.alloc(a, u8, total);
        errdefer mem.free(a, bytes);
        const list = try mem.alloc(a, []const u8, argc as usize);
        var at: usize = 0;
        for (0 .. argc as usize) |i| {
            const s = argv[i];
            const len = c_len(s);
            for (0..len) |k| bytes[at + k] = s[k];
            list[i] = bytes[at .. at + len];
            at += len;
        }
        return .{ .list, .bytes };
    }
}

fn c_len(s: [*]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

// 按 MSVC 运行时的规矩把一行分成参数：空格 / 制表符分隔；引号里的空白算参数的；2n 个反斜杠加引号是 n 个反斜杠、引号换进出，
// 2n+1 个是 n 个反斜杠加一个引号；引号里两个引号是一个引号；别处的反斜杠照原样。第 0 个（程序）不管反斜杠：引号引起来的到下一个引号
pub fn split_command_line(a: mem.Allocator, line: []const u8) mem.Error!Args {
    const bytes = try mem.alloc(a, u8, line.len); // 分出来只会变短
    errdefer mem.free(a, bytes);
    var ends: List(usize) = .{}; // 每个参数在 bytes 里的 [开头, 末尾)
    defer ends.deinit(a);
    var out: usize = 0;
    var i: usize = 0;
    // 程序
    if (line.len > 0) {
        const start = out;
        if (line[0] == '"') {
            i = 1;
            while (i < line.len and line[i] != '"') : (i += 1) {
                bytes[out] = line[i];
                out += 1;
            }
            if (i < line.len) i += 1;
        } else {
            while (i < line.len and line[i] != ' ' and line[i] != '\t') : (i += 1) {
                bytes[out] = line[i];
                out += 1;
            }
        }
        try ends.push(a, start);
        try ends.push(a, out);
    }
    while (true) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len) break;
        const start = out;
        var quoted = false;
        while (i < line.len) {
            const ch = line[i];
            if (!quoted and (ch == ' ' or ch == '\t')) break;
            if (ch == '\\') {
                var k = i;
                while (k < line.len and line[k] == '\\') k += 1;
                const slashes = k - i;
                if (k < line.len and line[k] == '"') {
                    for (0 .. slashes / 2) |_| {
                        bytes[out] = '\\';
                        out += 1;
                    }
                    if (slashes % 2 == 1) {
                        bytes[out] = '"';
                        out += 1;
                        i = k + 1;
                    } else {
                        i = k; // 引号下一轮当进出
                    }
                } else {
                    for (0..slashes) |_| {
                        bytes[out] = '\\';
                        out += 1;
                    }
                    i = k;
                }
            } else if (ch == '"') {
                if (quoted and i + 1 < line.len and line[i + 1] == '"') {
                    bytes[out] = '"';
                    out += 1;
                    i += 2;
                } else {
                    quoted = !quoted;
                    i += 1;
                }
            } else {
                bytes[out] = ch;
                out += 1;
                i += 1;
            }
        }
        try ends.push(a, start);
        try ends.push(a, out);
    }
    const list = try mem.alloc(a, []const u8, ends.items.len / 2);
    for (0..list.len) |k| list[k] = bytes[ends.items[2 * k]..ends.items[2 * k + 1]];
    return .{ .list, .bytes };
}

// 当前目录（新分配的一份，用完 mem.free；分隔符是系统的）
pub fn cwd(a: mem.Allocator) mem.Error![]u8 {
    if (builtin.os == .windows) {
        var w: [32768]u16 = undefined;
        const n = GetCurrentDirectoryW(w.len as u32, &w);
        if (n == 0 or n >= w.len) return mem.dupe(a, u8, ".");
        const len = WideCharToMultiByte(65001, 0, &w, n as i32, null, 0, null, null);
        const out = try mem.alloc(a, u8, len as usize);
        _ = WideCharToMultiByte(65001, 0, &w, n as i32, out.ptr, len, null, null);
        return out;
    } else {
        var buf: [4096]u8 = undefined;
        const p = getcwd(&buf, buf.len) orelse return mem.dupe(a, u8, ".");
        return mem.dupe(a, u8, p[0..c_len(p)]);
    }
}

// 换这个进程的当前目录（整个进程的：别的线程同时按相对路径开文件时不安全，同 C 的 chdir）；不是文件夹、没有都是 not_found
pub fn set_cwd(path: []const u8) ProcessError!void {
    const a = heap.gpa();
    if (builtin.os == .windows) {
        var w: List(u16) = .{};
        defer w.deinit(a);
        try append_wide(a, path, &w, true);
        if (SetCurrentDirectoryW(w.items.ptr) == 0) return error.not_found;
    } else {
        const z = try c_string(a, path);
        defer mem.free(a, z);
        if (chdir(z.ptr as [*:0]const u8) != 0) return error.not_found;
    }
}

extern fn SetCurrentDirectoryW(path: [*]const u16) i32;
extern fn chdir(path: [*:0]const u8) i32;

// 放临时文件的文件夹（新分配的一份，用完 mem.free；同 Go 的 os.TempDir、Rust 的 env::temp_dir，2026-12-13 从编译器的测试里收拢来的）：
// Windows 的 GetTempPathW（按 TMP、TEMP、USERPROFILE 的先后，去掉结尾的 \）；别的系统看 TMPDIR，没有时是 /tmp（安卓是 /data/local/tmp）
pub fn temp_dir(a: mem.Allocator) mem.Error![]u8 {
    if (builtin.os == .windows) {
        var w: [261]u16 = undefined;
        var n = GetTempPathW(w.len as u32, &w);
        if (n == 0 or n >= w.len) return mem.dupe(a, u8, ".");
        if (n > 1 and (w[n - 1] == '\\' or w[n - 1] == '/')) n -= 1;
        const len = WideCharToMultiByte(65001, 0, &w, n as i32, null, 0, null, null);
        const out = try mem.alloc(a, u8, len as usize);
        _ = WideCharToMultiByte(65001, 0, &w, n as i32, out.ptr, len, null, null);
        return out;
    } else {
        if (try env_var(a, "TMPDIR")) |d| {
            if (d.len != 0) return d;
            mem.free(a, d);
        }
        return mem.dupe(a, u8, if (posix.bionic) "/data/local/tmp" else "/tmp");
    }
}

// 正在跑的这个程序的可执行文件的全路径（新分配的一份，用完 mem.free；同 Zig 的 selfExePath）：Windows 的 GetModuleFileNameW、
// 在 PATH 里找程序（Windows 上找 名字.exe；list_sep、exe_suffix 在同目录的 path.bsl）：找到的完整路径（从 a 分配），没有是 null
pub fn find_program(io: Io, a: mem.Allocator, name: []const u8) mem.Error!?[]u8 {
    const all = (try env_var(a, "PATH")) orelse return null;
    defer mem.free(a, all);
    var dirs = all.split(list_sep);
    while (dirs.next()) |d| {
        if (d.len == 0) continue;
        const full = try fmt.alloc_print(a, $"{d}/{name}{exe_suffix}");
        if (exists(io, full)) return full;
        mem.free(a, full);
    }
    return null;
}

// Linux 读 /proc/self/exe 这个链接。找放在程序旁边的文件（库、配置）用；拿不到是 null
pub fn exe_path(a: mem.Allocator) mem.Error!?[]u8 {
    if (builtin.os == .windows) {
        var w: [32768]u16 = undefined;
        const n = GetModuleFileNameW(null, &w, w.len as u32);
        if (n == 0 or n >= w.len) return null;
        const len = WideCharToMultiByte(65001, 0, &w, n as i32, null, 0, null, null);
        const out = try mem.alloc(a, u8, len as usize);
        _ = WideCharToMultiByte(65001, 0, &w, n as i32, out.ptr, len, null, null);
        return out;
    } else if (builtin.os == .macos) {
        // 没有 /proc：dyld 给的路径（可能经符号链接、带 ..），realpath 理成真的全路径
        var raw: [4096]u8 = undefined;
        var size: u32 = raw.len as u32;
        if (_NSGetExecutablePath(&raw, &size) != 0) return null;
        var real: [4096]u8 = undefined;
        const p: [*:0]const u8 = realpath(&raw, &real) orelse (&raw as [*:0]const u8); // 理不了（不大可能）就用 dyld 给的
        var n: usize = 0;
        while (p[n] != 0) n += 1;
        return try mem.dupe(a, u8, p[0..n]);
    } else {
        var buf: [4096]u8 = undefined;
        const n = readlink("/proc/self/exe", &buf, buf.len);
        if (n <= 0 or (n as usize) >= buf.len) return null;
        return try mem.dupe(a, u8, buf[0 .. n as usize]);
    }
}

// 结束整个进程、退出码是 code（C 的 exit：atexit 登记的和 C 的缓冲照常收尾；还没跑的 defer 不跑，同 Zig 的 process.exit）
// main 只能是 void / !void：要别的退出码就收尾以后调它
pub fn exit(code: u8) noreturn {
    c_exit(code as i32);
}

@link_name("exit") extern fn c_exit(code: i32) noreturn;
extern fn _NSGetExecutablePath(buf: [*]u8, size: *u32) i32;
extern fn realpath(path: [*]const u8, resolved: [*]u8) ?[*:0]const u8;

// ---------------------------------------------------------------- 环境变量

// 环境变量 name 的值（新分配的一份，用完 mem.free）；没有这个变量是 null
pub fn env_var(a: mem.Allocator, name: []const u8) mem.Error!?[]u8 {
    if (name.len == 0 or name.len >= 256) return null;
    if (builtin.os == .windows) {
        var wname: [256]u16 = undefined;
        const n = MultiByteToWideChar(65001, 0, name.ptr, name.len as i32, &wname, 255);
        if (n <= 0) return null;
        wname[n as usize] = 0;
        var wval: [32768]u16 = undefined; // 环境变量最长 32767 个 UTF-16 码元
        const len = GetEnvironmentVariableW(&wname, &wval, wval.len as u32);
        if (len == 0 or len >= wval.len) return null;
        const bytes = WideCharToMultiByte(65001, 0, &wval, len as i32, null, 0, null, null);
        const out = try mem.alloc(a, u8, bytes as usize);
        _ = WideCharToMultiByte(65001, 0, &wval, len as i32, out.ptr, bytes, null, null);
        return out;
    } else {
        var z: [256]u8 = undefined;
        for (name, 0..) |b, i| z[i] = b;
        z[name.len] = 0;
        const v = getenv(&z) orelse return null;
        var len: usize = 0;
        while (v[len] != 0) len += 1;
        return try mem.dupe(a, u8, v[0..len]);
    }
}

// 设这个进程的环境变量，之后起的子进程继承；value 是 null 时删掉。改的是整个进程的：别的线程同时读环境变量时不安全（同 C 的 setenv）
pub fn set_env(name: []const u8, value: ?[]const u8) ProcessError!void {
    const a = heap.gpa();
    if (builtin.os == .windows) {
        var wname: List(u16) = .{};
        defer wname.deinit(a);
        try append_wide(a, name, &wname, true);
        var wval: List(u16) = .{};
        defer wval.deinit(a);
        if (value) |v| try append_wide(a, v, &wval, true);
        _ = SetEnvironmentVariableW(wname.items.ptr, if (value != null) wval.items.ptr else null);
    } else {
        const zname = try c_string(a, name);
        defer mem.free(a, zname);
        if (value) |v| {
            const zval = try c_string(a, v);
            defer mem.free(a, zval);
            _ = setenv(zname.ptr as [*:0]const u8, zval.ptr as [*:0]const u8, 1);
        } else {
            _ = unsetenv(zname.ptr as [*:0]const u8);
        }
    }
}

// 这个进程的全部环境变量，一项一个 "名字=值"（同 Rust 的 env::vars；Windows 上 "=C:" 这类记各个盘的当前目录的隐藏项不算），用完 deinit
pub fn environ(a: mem.Allocator) mem.Error!Args {
    var bytes: List(u8) = .{};
    errdefer bytes.deinit(a);
    var ends: List(usize) = .{};
    defer ends.deinit(a);
    if (builtin.os == .windows) {
        if (GetEnvironmentStringsW()) |block| {
            defer _ = FreeEnvironmentStringsW(block);
            var i: usize = 0;
            while (block[i] != 0) {
                var n: usize = 0;
                while (block[i + n] != 0) n += 1;
                if (block[i] != '=') {
                    const len = WideCharToMultiByte(65001, 0, block + i, n as i32, null, 0, null, null);
                    const start = bytes.items.len;
                    try bytes.ensure_capacity(a, start + len as usize);
                    _ = WideCharToMultiByte(65001, 0, block + i, n as i32, bytes.items.ptr + start, len, null, null);
                    bytes.items = bytes.items.ptr[0 .. start + len as usize];
                    try ends.push(a, start);
                    try ends.push(a, bytes.items.len);
                }
                i += n + 1;
            }
        }
    } else if (bs_environ()) |env| {
        var k: usize = 0;
        while (env[k]) |s| : (k += 1) {
            var n: usize = 0;
            while (s[n] != 0) n += 1;
            try ends.push(a, bytes.items.len);
            try bytes.append_slice(a, s[0..n]);
            try ends.push(a, bytes.items.len);
        }
    }
    const all = try bytes.to_owned_slice(a);
    const list = try mem.alloc(a, []const u8, ends.items.len / 2);
    for (0..list.len) |k| list[k] = all[ends.items[2 * k]..ends.items[2 * k + 1]];
    return .{ .list, .bytes = all };
}

extern fn GetEnvironmentStringsW() ?[*]u16;
extern fn FreeEnvironmentStringsW(block: [*]u16) i32;

fn c_string(a: mem.Allocator, s: []const u8) ProcessError![]u8 {
    const z = try mem.alloc(a, u8, s.len + 1);
    for (s, 0..) |b, i| z[i] = b;
    z[s.len] = 0;
    return z;
}

extern fn SetEnvironmentVariableW(name: [*]const u16, value: ?[*]const u16) i32;
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: i32) i32;
extern fn unsetenv(name: [*:0]const u8) i32;
extern fn GetEnvironmentVariableW(name: [*]const u16, buf: [*]u16, size: u32) u32;
extern fn WideCharToMultiByte(cp: u32, flags: u32, src: [*]const u16, n: i32, dst: ?[*]u8, cap: i32, def: ?*anyopaque, used: ?*i32) i32;
extern fn getenv(name: [*]const u8) ?[*]const u8;
extern fn GetCommandLineW() [*]const u16;
extern fn GetCurrentDirectoryW(size: u32, buf: [*]u16) u32;
extern fn GetTempPathW(size: u32, buf: [*]u16) u32;
extern fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, size: u32) u32;
extern fn getcwd(buf: [*]u8, size: usize) ?[*]const u8;
extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;
extern fn bs_rt_args(argc: *i32) [*][*]const u8;
