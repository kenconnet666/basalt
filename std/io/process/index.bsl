//*
子进程（std.md 第 3.3 节）：起子进程（标准输入 / 输出 / 错误可以接管道、不要、或者跟着父进程）、等它结束、结束它和它起的整棵进程树；
run 起一个、两个管道一起读收齐输出、等它结束；最后一个参数还能限时（到时间连它起的进程一起结束）。

    var out = try io.process.run(fs, a, .{ .argv = &.{ "git", "status", "--short" } });
    // 用完后调用 out.deinit(a)，提前返回也要释放。
    if (out.code != 0) io.eprint($"git: {out.stderr}");

Windows：参数按 MSVC 的规矩拼成一行交给 CreateProcessW；子进程只继承给它的那三个句柄（PROC_THREAD_ATTRIBUTE_HANDLE_LIST，
不会把父进程别的可继承句柄漏过去）；每个子进程放进一个作业对象，kill 用 TerminateJobObject 连孙进程一起结束；
打包的应用（商店版的 pwsh、python）不许创建时就放进作业，先挂起、放进去、再放行；
管道是命名管道（父进程这头在事件版里是 overlapped、接完成端口，子进程那头是普通的）。
Linux、macOS：posix_spawnp（argv[0] 按 PATH 找），子进程自己一个进程组，kill 时整组 SIGKILL——标准输入输出都是这边的终端的例外：
留在同一个组里才读得了终端、收得到 Ctrl+C，kill 只结束它自己；管道带 CLOEXEC（posix.pipe_cloexec）。
等结束：阻塞版 WaitForSingleObject / waitpid；事件版 Windows 用 RegisterWaitForSingleObject（线程池的回调把完成包投进完成端口），
Linux 用 pidfd + io_uring 的 POLL_ADD（pidfd 开不了时退回 waitpid）。
伪终端（Command.terminal）：子进程以为对面是真的终端——有颜色、能全屏、一个个按键地读（终端模拟器、要跑交互程序的用）：

    var sh = try io.process.spawn(fs, .{ .argv = &.{"bash"}, .terminal = .{ .cols = 120, .rows = 30 } });
    try sh.stdin.!.write_all(fs, "ls\r");           // 写进去的是按键（回车是 \r）
    const n = try sh.stdout.!.read(fs, &buf);        // 读出来的是它画的：带转义序列，错误输出也在里面；它结束以后读到 0
    sh.resize(.{ .cols = 80, .rows = 24 });

Windows 是 ConPTY（CreatePseudoConsole，Windows 10 1809 起），POSIX 是 /dev/ptmx、posix_openpt 那一对，子进程自己一个会话、拿它当控制终端。
后台进程（spawn_detached，常驻的服务用）：不进作业、不跟着父进程的控制台 / 终端，父进程不等它。
本进程被要求停下（Ctrl+C、关终端、kill）：catch_stop 接过来自己收尾。
边界（自己定的）：等结束不响应取消（要停先 kill 再 wait）；退出码 Linux 上被信号结束的是 128 + 信号号（同 shell）；
环境变量跟着父进程，Command.env 里给的那几个改了再给它（父进程自己的不动）；wait 先关掉 stdin 的管道（不然读标准输入的子进程一直等）。
*//

pub import .cli; // 命令行参数读成一个结构体

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.text.ascii;
import std.heap;
import std.core.time;
import std.core.collections.{List, RawList};
import std.thread.sync;
pub import std.thread.sync.{Event}; // catch_stop 给的
import ..event.group.{Group};
import ..event.locks;
import ..fs.{File, Io};
import ..path.{exe_suffix, list_sep};
import ..fs.{exists};

/// 子进程的一个标准流：跟着父进程、接一个管道（Child 里拿到父进程这头）、不要（接到空设备）、接到开着的文件（同 shell 的 > 和 <）：
///     const log = try fs.create("build.log");
///     var child = try process.spawn(fs, .{ .argv, .stdout = .{ .file = log }, .stderr = .stdout });
/// 文件从现在读到、写到的地方接着；还是自己的，起完就可以关。给它以后这边别再写同一个（要一起写的用 append 打开）。
/// 别的子进程的 stdout（接了管道的）也行：两个程序串起来，不经过 shell
pub const Stdio = union(enum) { inherit, pipe, ignore, file: File };

/// 标准错误：同 Stdio，还能跟着标准输出走（shell 的 2>&1）：两样照写的先后混在一处
pub const Stderr = union(enum) {
    inherit, pipe, ignore, file: File, stdout,

    // 单独接的是什么；跟着标准输出的，接好它以后再照着接
    pub fn alone(self: Stderr) Stdio {
        return switch (self) {
            .inherit, .stdout => .inherit,
            .pipe => .pipe,
            .ignore => .ignore,
            .file => |f| .{ .file = f }
        };
    }
};

// 子进程的一个环境变量：给值是设成它，null 是不给子进程（同 Rust 的 Command::env / env_remove）
pub const EnvVar = struct { name: []const u8, value: ?[]const u8 };

// 伪终端多大（几列、几行）
pub const TermSize = struct { cols: u16 = 80, rows: u16 = 24 };

pub const Command = struct {
    argv: []const []const u8, // argv[0] 是程序，没有路径时按 PATH 找
    // 要起的程序，给了时 argv[0] 只是交给它的名字（同 Python 的 executable）：比如程序用绝对路径找、argv[0] 写成相对 cwd 的，
    // 程序拿 argv[0] 重起自己时（libFuzzer 的 -merge）不带空格。Windows 上相对路径按父进程的当前目录算
    program: ?[]const u8 = null,
    cwd: ?[]const u8 = null, // 子进程的当前目录；空是跟着父进程
    // 在父进程的环境上改这几个再给子进程（同一个名字写了几次的，最后那个算）；父进程自己的不动，几个线程同时起不同环境的子进程也行
    env: []const EnvVar = &.{},
    stdin: Stdio = .inherit,
    stdout: Stdio = .inherit,
    stderr: Stderr = .inherit,
    // 给了：起在一个这么大的伪终端里，三个标准流都是它（上面三个不看），Child.stdin / stdout 是对着它的两头，没有 stderr（见文件头）。
    // TERM 这些环境变量不替你设：自己是哪种终端只有调的人知道，写在 env 里
    terminal: ?TermSize = null,
    /// 以后要用 Child.stop 请它停下的写上：自己一个进程组。Windows 上不写就请不了（那一下会连自己一起打到，只好直接结束），
    /// 写了以后终端里按的 Ctrl+C 到不了它，归起它的人管；POSIX 上接了管道的本来就这样，写不写一样
    own_group: bool = false,
    line: ?[]const u8 = null, // 内部用：process.shell 给的那一行（有它时 argv 不看）
};

/// 交给系统的命令行去跑的一整行：管道、重定向、&&、通配符都行（Windows 是 cmd，别的系统是 sh；两边的写法不一样，能用
/// argv 说清的用 argv）。别的选项照旧添上：
///     const out = try process.run(fs, a, process.shell("git log --oneline | head -5"));
///     var child = try process.spawn(fs, .{ ..process.shell(line), .cwd = dir, .stdout = .pipe });
/// 拼进别人给的字（文件名、输入框里的）以前想清楚：里面的 ; & | 也照命令跑
@also_called("sh", "system", "exec_shell", "run_shell", "shell_command", "popen")
pub fn shell(line: []const u8) Command {
    return .{ .argv = if (builtin.os == .windows) &.{"cmd.exe"} else &.{"sh"}, .line };
}

// 批处理（.bat、.cmd，npm 装的工具多半是它）也能直接起，参数不会被 cmd 当成命令（append_batch_line）。
// not_found：程序或者 cwd 找不到；invalid_argument：argv 是空的、参数或者环境变量里有 0 字节、给批处理的参数里有换行、环境变量的名字不对（空的、有等号）；
// args_too_long：整条命令太长（Windows 上全部加起来 32767 个字，Linux 上一个参数 128 KiB）——写进文件、把文件的路径给程序

// 起来的子进程：wait 或者 kill + wait 收尾（不 wait 的话句柄 / 僵尸进程留着）。
// 几个协程、几个线程可以同时用同一个（传它的指针）：一个等着它结束，另一个请它停、结束它、看它退了没有；等几次都是同一个退出码
pub const Child = struct {
    handle: i64, // Windows：进程句柄；Linux：pid
    job: i64, // Windows：作业对象；Linux：不用
    stdin: ?File = null, // 接了管道的：父进程这头
    stdout: ?File = null,
    stderr: ?File = null,
    terminal: ?*Terminal = null, // 起在伪终端里的：换大小、收尾用（wait / try_wait 收掉）
    own_group: bool = false, // 起的时候写了（Command.own_group）
    pid: u32 = 0,
    fate: Fate = .{},

    /// 进程号（结束以后也是它）
    pub fn id(self: *const Child) u32 {
        return self.pid;
    }

    // 等它结束，返回退出码；先关掉 stdin 的管道；stdout / stderr 的管道要自己关（读完以后）。
    // 所在的协程被取消时把它（连它起的）结束掉再回来，同 run：不然整个组要等到它自己跑完。要它接着跑的用 spawn_detached
    @also_called("join", "wait_for_exit")
    pub fn wait(self: *Child, io: Io) u32 {
        if (self.take_stdin()) |f| io.close(f);
        return io.process_wait(self);
    }

    // 不等：结束了给退出码（收掉了，不用再 wait），还在跑是 null（同 Rust 的 try_wait）；stdin 的管道照旧归调用方
    @also_called("poll")
    pub fn try_wait(self: *Child) ?u32 {
        var g = self.fate.lock.lock();
        defer g.deinit();
        return self.fate.code ?? self.settle(os_try_collect(self) ?? return null);
    }

    // 伪终端换个大小（子进程会收到通知、自己重画）；不是起在伪终端里的、已经结束了的什么也不做
    pub fn resize(self: *Child, size: TermSize) void {
        var g = self.fate.lock.lock();
        defer g.deinit();
        if (self.terminal) |t| t.resize(size);
    }

    /// 体面地停：请它停下（它用 process.catch_stop 接得到），等它收尾最多 grace；还没完、请不到的，连它起的进程一起结束。
    /// 给退出码，同 wait，之后不用再 wait。先关掉 stdin 的管道：读到头就退的程序这一下就够了
    ///     var server = try process.spawn(fs, .{ .argv = &.{"./server"}, .own_group = true });
    ///     …
    ///     const code = server.stop(fs, .from_secs(5));
    @also_called("terminate", "graceful_stop", "stop_gracefully", "shutdown", "send_signal", "signal", "interrupt")
    pub fn stop(self: *Child, io: Io, grace: time.Duration) u32 {
        const began = time.Instant.now();
        if (self.terminal == null) if (self.take_stdin()) |f| {
            io.close(f);
            if (self.ends_within(io, began, #min(grace, .from_ms(100)))) |code| return code; // 读到头自己就退的：别抢在它前面打断
        };
        if (self.ask_to_stop()) { if (self.ends_within(io, began, grace)) |code| return code; }
        self.kill(io);
        return self.wait(io);
    }

    // 从 began 起 most 以内结束了的给退出码
    fn ends_within(self: *Child, io: Io, began: time.Instant, most: time.Duration) ?u32 {
        while (true) {
            if (self.try_wait()) |code| return code;
            if (began.elapsed() >= most) return null;
            io.sleep(.from_ms(5)) catch return null; // 所在的协程被取消了：不等了
        }
    }

    /// 只请、不等：POSIX 是给它那一组发 SIGTERM（伪终端里的是 SIGHUP，shell 不理 SIGTERM）；Windows 是 Ctrl+Break（要 own_group）、
    /// 有窗口的叫它关窗口。请到了没有：Windows 上没写 own_group、又没有窗口的是 false；伪终端里的往 stdin 写 "\x03"
    pub fn ask_to_stop(self: *Child) bool {
        var g = self.fate.lock.lock();
        defer g.deinit();
        return self.fate.code == null and os_ask_to_stop(self);
    }

    // 结束它和它起的进程（不等：之后还要 wait 收尾）。要它先收尾的用 stop
    pub fn kill(self: *Child, io: Io) void {
        io.process_kill(self);
    }

    fn take_stdin(self: *Child) ?File {
        var g = self.fate.lock.lock();
        defer g.deinit();
        return mem.replace(&self.stdin, null);
    }

    /// 要等它结束以前叫（起等待的那几处：wait_blocking、事件循环）：已经收掉了的给退出码，不用等；不然记上多一个在等的，
    /// 它结束以后叫 leave
    pub fn enter(self: *Child) ?u32 {
        var g = self.fate.lock.lock();
        defer g.deinit();
        if (self.fate.code == null) self.fate.waiting += 1;
        return self.fate.code;
    }

    /// 等到它结束了（ended），给退出码；没等成、换个办法再等的写 false
    pub fn leave(self: *Child, ended: bool = true) u32 {
        var g = self.fate.lock.lock();
        defer g.deinit();
        self.fate.waiting -= 1;
        if (!ended and self.fate.code == null) return 0;
        return self.settle(self.fate.code ?? os_collect(self));
    }

    // 知道退出码了；拿着锁叫。句柄等在等的都走了才关：它们手里还拿着
    fn settle(self: *Child, code: u32) u32 {
        self.fate.code = code;
        if (self.terminal) |t| t.end();
        self.terminal = null;
        if (self.fate.waiting == 0 and !self.fate.closed) {
            self.fate.closed = true;
            os_release(self);
        }
        return code;
    }
};

// 一个子进程的收场（拿着锁动）：收掉以后它的号可能给了别的程序，停、结束都不再碰它
const Fate = struct {
    lock: sync.Mutex = .{},
    waiting: u32 = 0, // 正等着它结束的有几个
    code: ?u32 = null, // 收掉了：退出码
    closed: bool = false
};

// 起一个子进程
@also_called("start", "popen", "create_process")
pub fn spawn(io: Io, cmd: Command) !Child {
    return io.process_spawn(&cmd);
}

// 在前台跑一个程序到它结束，给退出码（同 C 的 system、shell 起程序）：标准流、终端都是它的，Ctrl+C 归它管——这边不跟着死，
// 等得到它收完尾。包着别的程序跑的命令（build && run、包管理器跑脚本）用这个，不用 spawn 再 wait。
// Windows 上这个进程被强行结束时它（连它起的）也结束
pub fn run_foreground(io: Io, cmd: Command) !u32 {
    const front = Front.begin();
    defer front.end();
    var c = try spawn(io, cmd);
    front.tie(&c);
    return c.wait(io);
}

// 起一个后台进程，不等它（常驻的服务：句柄当场放掉，父进程退了它照跑）。Windows：不进作业、能脱离父进程所在的作业就脱离，
// 自己一个隐藏的控制台（CREATE_NO_WINDOW：它再起的控制台程序也不弹窗）、自己一个进程组；POSIX：自己一个会话（关终端的 SIGHUP、Ctrl+C 都到不了）。
// 标准流一般给 .ignore（跟着父进程的话，父进程的管道要等它也退了才关）
pub fn spawn_detached(cmd: Command) !void {
    if (cmd.argv.len == 0) return error.invalid_argument;
    var c = try os_spawn(&cmd, false, true);
    os_release(&c);
}

// run 的结果：标准输出、标准错误（从给 run 的分配器分配）和退出码
pub const Output = struct {
    stdout: []u8,
    stderr: []u8,
    code: u32,
    timed_out: bool = false, // 限的时间到了、是我们结束的它（code 是被结束的退出码）

    pub fn deinit(self: *Output, a: mem.Allocator) void {
        mem.free(a, self.stdout);
        mem.free(a, self.stderr);
    }
};

pub const RunOptions = struct {
    // 到时间还没结束：连它起的进程一起结束（Output.timed_out）；null 是一直等
    timeout: ?time.Duration = null,
    /// 从标准输入交给它的（同 Python 的 input=）：边写边读它的输出，多长都不会互相卡住。cmd.stdin 不用管
    input: ?[]const u8 = null,
};

/// 起一个子进程、收齐它的标准输出和标准错误（两个管道一起读：一个满了不会卡住另一个）、等它结束。要限时、要喂标准输入的
/// 写在最后：try process.run(fs, a, .{ .argv }, .{ .timeout = .from_secs(5) })，到时间了 .timed_out 是真
// 限时、取消：这里等的是“两个管道都读完了”（Event.wait_timeout，事件版不占线程）。到时间了、被取消了就连它起的进程一起结束——
// 它自己退了、它起的后台进程还拿着管道的也算没完（同 Python 的 subprocess.run）。被取消了的是 error.canceled
@also_called("exec", "system", "check_output", "output", "run_timeout")
pub fn run(io: Io, a: mem.Allocator, cmd: Command, opts: RunOptions = .{}) !Output {
    var c = cmd;
    if (c.stdout is .inherit) c.stdout = .pipe; // 说了要去哪的（文件、不要）照说的
    if (c.stderr is .inherit) c.stderr = .pipe;
    if (opts.input != null) c.stdin = .pipe;
    var child = try spawn(io, c);
    var watch = Watch.open(&child); // Linux 趁还没人收掉它先开 pidfd
    defer watch.deinit();
    // 读的时候用线程安全的 gpa，读完在这个线程上拷进 a——阻塞版里读的在别的线程上，a 可以是 Arena 这类不能几个线程同时
    // 用的（2026-12-12 用例的流水线踩过：两个线程同时从一个 Arena 要内存，stdout 里混进 0xaa）
    var out = Drain{ .f = child.stdout, .a = heap.gpa() };
    defer out.deinit();
    var err = Drain{ .f = child.stderr, .a = heap.gpa() };
    defer err.deinit();
    var ends = Ends{};
    var g = Group.init(io, a);
    if (opts.input) |text| g.spawn(feed, .{ io, &child, text }) catch feed(io, &child, text);
    for x in [_]*Drain{ &out, &err } { g.spawn(drain, .{ io, x, &ends }) catch drain(io, x, &ends); } // 起不了并发的：一个个读
    const stopped = await_end(io, &child, &watch, &ends.done, opts.timeout);
    if (stopped != null) child.kill(io); // 管道随之关掉，读的那两个读完回来
    g.wait();
    for x in [_]*Drain{ &out, &err } { if (x.f) |f| io.close(f); }
    child.stdout = null;
    child.stderr = null;
    const code = child.wait(io);
    if (stopped) |why| { if (why != error.timed_out) return why; }
    if (out.failed or err.failed) return error.out_of_memory;
    return .{
        .stdout = mem.dupe(a, u8, out.got.items),
        .stderr = mem.dupe(a, u8, err.got.items),
        .code,
        .timed_out = stopped != null
    };
}

// 等两个管道读完、子进程结束（不收掉它：收了以后它的号可能给了别人，不能再 kill）。等不到的给为什么：到时间、被取消
fn await_end(io: Io, child: *const Child, w: *const Watch, done: *locks.Event, timeout: ?time.Duration) ?anyerror {
    const began = time.Instant.now();
    const limit = timeout ?? forever;
    if (!(done.wait_timeout(io, limit) catch |e| return e)) return error.timed_out;
    if (timeout == null) return null;
    var pause = time.Duration.from_ms(1); // 管道关了，多半马上就结束；自己关了标准流接着跑的，隔一会儿看一眼
    while (!w.exited_within(child, 0)) {
        if (began.elapsed().ns >= limit.ns) return error.timed_out;
        io.sleep(pause) catch |e| return e;
        pause = .from_ns(#min(pause.ns * 2, 16_000_000));
    }
    return null;
}

const forever = comptime time.Duration.from_secs(100 * 365 * 24 * 3600);

// 写完就关掉它的标准输入；它没读完就走了的（head -1）照常
fn feed(io: Io, child: *Child, text: []const u8) void {
    const f = child.stdin ?? return;
    f.write_all(io, text) catch {};
    io.close(f);
    child.stdin = null;
}

// 不收掉子进程、限时等它结束：按系统的 ExitWatch（Windows 等进程句柄，Linux 等 pidfd 可读，开不了 pidfd 的旧内核不限时）
const Watch = ExitWatch;

// 收一个管道
const Drain = struct {
    f: ?File, // 没接管道的是空的
    a: mem.Allocator,
    got: RawList(u8) = .{},
    failed: bool = false,

    fn deinit(self: *Drain) void {
        self.got.deinit(self.a);
    }
};

// 两个管道都读完时 done
const Ends = struct { left: u32 = 2, done: locks.Event = .{} };

// 读到管道的另一头关掉；要不到内存时 failed，接着读完扔掉（子进程不会因为管道满了卡住）
fn drain(io: Io, into: *Drain, ends: *Ends) void {
    defer if (#atomic_rmw(&ends.left, .sub, 1, .acq_rel) == 1) ends.done.set(io);
    const f = into.f ?? return;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = f.read(io, &buf) catch return;
        if (n == 0) return;
        if (!into.failed) into.got.append_slice(into.a, buf[0..n]);
    }
}

// ---------------------------------------------------------------- 两个版本共用：起进程、阻塞地等、结束
// （按系统的实现在 process_os.windows.bsl / process_os.posix.bsl：os_spawn、os_wait 这些，build.md 第 1 节的按目标挑实现）

extern fn bs_error_about(text: [*]const u8, n: usize) void;
extern fn bs_flush_stdout() void;

// 起子进程；overlapped：Windows 上父进程这头的管道是 overlapped 的（事件版接完成端口）
pub fn spawn_child(cmd: *const Command, overlapped: bool) !Child {
    if (cmd.argv.len == 0) return error.invalid_argument;
    errdefer bs_error_about(cmd.argv[0].ptr, cmd.argv[0].len); // 起不来：说是哪个程序
    bs_flush_stdout(); // 它和我们写的是同一处时：前面说的先出去，先后才对
    var c = try os_spawn(cmd, overlapped, false);
    c.pid = os_child_id(&c);
    return c;
}

// 阻塞地等子进程结束、收掉它的句柄，返回退出码
pub fn wait_blocking(c: *Child) u32 {
    if (c.enter()) |code| return code;
    os_wait_end(c);
    return c.leave();
}

// 结束子进程和它起的进程（Windows：整个作业；Linux：整个进程组）；已经收掉了的不碰
pub fn kill_child(c: *Child) void {
    var g = c.fate.lock.lock();
    defer g.deinit();
    if (c.fate.code == null) os_kill(c);
}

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
@also_called("argv", "get_args", "command_line", "args_alloc")
pub fn args(a: mem.Allocator) !Args {
    return os_args(a);
}

// argv 按 MSVC 运行时（CommandLineToArgvW）的规矩拼成一行：有空白、引号或者是空的参数加引号；
// 引号前的反斜杠加倍再转义引号，结尾引号前的反斜杠加倍
pub fn append_command_line(a: mem.Allocator, argv: []const []const u8, arg8: *RawList(u8)) !void {
    for arg, i in argv, [0..) {
        for ch in arg { if (ch == 0) return error.invalid_argument; }
        if (i > 0) arg8.push(a, ' ');
        var plain = arg.len > 0;
        for ch in arg {
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == 0x0b or ch == '"') plain = false;
        }
        if (plain) {
            arg8.append_slice(a, arg);
            continue;
        }
        arg8.push(a, '"');
        var slashes: usize = 0;
        for ch in arg {
            if (ch == '\\') {
                slashes += 1;
                continue;
            }
            const times = if (ch == '"') slashes * 2 + 1 else slashes;
            for _ in [0..times) { arg8.push(a, '\\'); }
            slashes = 0;
            arg8.push(a, ch);
        }
        for _ in [0 .. slashes * 2) { arg8.push(a, '\\'); }
        arg8.push(a, '"');
    }
}

/// 是不是批处理（.bat、.cmd）。末尾的点和空格 Windows 不看，照样算
pub fn is_batch(program: []const u8) bool {
    const name = program.trim_end(" .");
    return name.len > 4 and (ascii.eql_ignore_case(name[^4..], ".bat") or ascii.eql_ignore_case(name[^4..], ".cmd"));
}

// 起批处理的那一行，接在 cmd.exe 后面：批处理是 cmd 来跑的，参数里的 & | % 这些在它眼里是另一条命令、一个变量，照 MSVC 的规矩拼的话
// 别人给的文件名、标题就能夹带命令进来（CVE-2024-24576）。规矩照 Rust 的：除了肯定没事的字都放进引号，引号写两个，
// % 前面垫一个空的变量让它展不开；带换行的、脚本名字里有 " ^ % 的起不了，是 error.invalid_argument
pub fn append_batch_line(a: mem.Allocator, script: []const u8, given: []const []const u8, out: *RawList(u8)) !void {
    if (script.len == 0 or script[^1] in .{ '\\', '/' } or script.index_of_any("\"^%") != null)
        return error.invalid_argument;
    out.append_slice(a, " /e:ON /v:OFF /d /c \"\"");
    for c in script { if (c < 0x20) return error.invalid_argument; out.push(a, if (c == '/') '\\' else c); }
    out.push(a, '"');
    for arg in given {
        for c in arg { if (c in .{ 0, '\r', '\n' }) return error.invalid_argument; }
        out.push(a, ' ');
        const quote = arg.len == 0
            or arg[^1] == '\\'
            or arg.any(|c| => c < 0x80 and !ascii.is_alnum(c) and !"#$*+-./:?@\\_".contains(&.{c}));
        if (quote) out.push(a, '"');
        var slashes: usize = 0;
        for c in arg {
            if (c == '\\') slashes += 1 else {
                if (c == '"') { for _ in [0..slashes) { out.push(a, '\\'); } out.push(a, '"'); }
                if (c == '%') out.append_slice(a, "%%cd:~,");
                slashes = 0;
            }
            out.push(a, c);
        }
        if (!quote) continue;
        for _ in [0..slashes) { out.push(a, '\\'); }
        out.push(a, '"');
    }
    out.push(a, '"');
}

// 按 MSVC 运行时的规矩把一行分成参数：空格 / 制表符分隔；引号里的空白算参数的；2n 个反斜杠加引号是 n 个反斜杠、引号换进出，
// 2n+1 个是 n 个反斜杠加一个引号；引号里两个引号是一个引号；别处的反斜杠照原样。第 0 个（程序）不管反斜杠：引号引起来的到下一个引号
pub fn split_command_line(a: mem.Allocator, line: []const u8) !Args {
    const bytes = mem.alloc(a, u8, line.len); // 分出来只会变短
    errdefer mem.free(a, bytes);
    var ends = List(usize).init(a); // 每个参数在 bytes 里的 [开头, 末尾)
    defer ends.deinit();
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
        ends.push(start);
        ends.push(out);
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
                    for _ in [0 .. slashes / 2) {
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
                    for _ in [0..slashes) {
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
        ends.push(start);
        ends.push(out);
    }
    const list = mem.alloc(a, []const u8, ends.items.len / 2);
    for k in [0..list.len) { list[k] = bytes[ends.items[2 * k]..ends.items[2 * k + 1]]; }
    return .{ .list, .bytes };
}

// 当前目录（新分配的一份，用完 mem.free；分隔符是系统的）
@also_called("getcwd", "get_cwd", "current_dir", "current_directory")
pub fn cwd(a: mem.Allocator) ![]u8 {
    return os_cwd(a);
}

// 换这个进程的当前目录（整个进程的：别的线程同时按相对路径开文件时不安全，同 C 的 chdir）；不是文件夹、没有都是 not_found
@also_called("chdir", "set_current_dir", "change_dir")
pub fn set_cwd(path: []const u8) !void {
    return os_set_cwd(path);
}

// 放临时文件的文件夹（新分配的一份，用完 mem.free；同 Go 的 os.TempDir、Rust 的 env::temp_dir，2026-12-13 从编译器的测试里收拢来的）：
// Windows 的 GetTempPathW（按 TMP、TEMP、USERPROFILE 的先后，去掉结尾的 \）；别的系统看 TMPDIR，没有时是 /tmp（安卓是 /data/local/tmp）
@also_called("tmpdir", "temp_path", "get_temp_path")
pub fn temp_dir(a: mem.Allocator) ![]u8 {
    return os_temp_dir(a);
}

// 在 PATH 里找程序（Windows 上找 名字.exe，没有再看 名字.cmd、名字.bat；list_sep、exe_suffix 在同目录的 path.bsl）：找到的完整路径（从 a 分配），没有是 null
@also_called("which", "look_path", "find_executable")
pub fn find_program(io: Io, a: mem.Allocator, name: []const u8) !?[]u8 {
    const all = (try env_var(a, "PATH")) ?? return null;
    defer mem.free(a, all);
    var dirs = all.split(list_sep);
    while (dirs.next()) |d| {
        if (d.len == 0) continue;
        const full = fmt.alloc_print(a, $"{d}/{name}{exe_suffix}");
        if (exists(io, full)) return full;
        mem.free(a, full);
        if (comptime builtin.os != .windows) continue;
        for more in [_][]const u8{ ".cmd", ".bat" } { // npm、pip 装的：名字.cmd
            const shim = fmt.alloc_print(a, $"{d}/{name}{more}");
            if (exists(io, shim)) return shim;
            mem.free(a, shim);
        }
    }
    return null;
}

// 正在跑的这个程序的可执行文件的全路径（新分配的一份，用完 mem.free；同 Zig 的 selfExePath）：Windows 的 GetModuleFileNameW、
// Linux 读 /proc/self/exe 这个链接。找放在程序旁边的文件（库、配置）用；拿不到是 null
@also_called("current_exe", "executable", "self_exe_path")
pub fn exe_path(a: mem.Allocator) !?[]u8 {
    return os_exe_path(a);
}

// 正在跑的这个进程的号（日志里、锁文件里写着是谁）；WASI 没有进程，总是 1
@also_called("pid", "getpid", "get_pid", "current_id")
pub fn id() u32 {
    return os_id();
}

// 结束整个进程、退出码是 code（C 的 exit：atexit 登记的和 C 的缓冲照常收尾；不会返回调用方继续清理，同 Zig 的 process.exit）
// main 只能是 void / !void：要别的退出码就收尾以后调它
@also_called("quit", "terminate", "abort")
pub fn exit(code: u8) noreturn {
    os_exit(code);
}

// 马上结束整个进程（不跑 atexit、不冲 C 的缓冲、不拿任何锁；Windows 是 TerminateProcess、别的是 _exit）：
// 进程已经卡死时用（别的线程拿着堆锁、加载器锁不放，exit 的收尾会跟着卡住），比如测试的看门狗
pub fn exit_now(code: u8) noreturn {
    os_exit_now(code);
}

var stop_asked: Event = .{};
var stop_caught: u32 = 0;

// 有人要这个程序停下——Ctrl+C、关掉终端窗口、kill（SIGTERM）、注销关机——平时系统直接结束进程；要先收尾的（服务把手上的请求做完、
// 写到一半的文件写好）接过来：从这时起不结束，给的事件变成 set，收尾、退出由程序自己做。
//
//     const stop = process.catch_stop();
//     try g.join_until_stop();            // 一组协程、几个服务：一起停，用这个就行，不用自己 catch_stop（io.Group）
//     while (!stop.is_set()) { … }        // 循环里看一眼；没别的事就 stop.wait()（占着这个线程，协程里经 io.run_blocking）
//
// 接过来以后再来一次就照平时的样子马上结束：收尾卡住了，再按一次 Ctrl+C 停得下来。叫几次都是同一个事件。
// 关窗口、注销关机时系统只等几秒（Windows 5 秒），到时间照样结束。子进程不归它：Windows 上同一个控制台里的子进程也收到 Ctrl+C，
// Linux、macOS 上共用终端的也是，别的（接了管道的）自己一个进程组、收不到，要停它用 Child.stop。WASI 没有信号：事件永远不来
@also_called(
    "on_ctrl_c", "ctrl_c", "on_interrupt", "on_signal", "handle_signals", "shutdown_signal", "set_ctrlc_handler",
    "notify_context"
)
pub fn catch_stop() *Event {
    if (#atomic_rmw(&stop_caught, .xchg, 1, .acq_rel) == 0) os_catch_stop();
    return &stop_asked;
}

/// 等到有人要这个程序停下（catch_stop 说的那几样），协程里用：别的协程照跑。被取消了是 error.canceled
///     try g.spawn(|| => { try process.until_stop(fs); crew.leave(); });
/// 要停的时候整组取消的，用 Group.join_until_stop
@also_called("wait_for_signal", "wait_for_stop", "ctrl_c", "wait_for_ctrl_c", "wait_for_shutdown")
pub fn until_stop(io: Io) !void {
    const stop = catch_stop();
    while (!stop.is_set()) try io.sleep(.from_ms(100)); // 信号处理函数里叫不醒事件循环：隔一会儿看一眼
}

// 系统的那边（信号处理函数、控制台的线程）叫：头一次记下来、给 true；已经在收尾了给 false。只碰原子量和唤醒，信号处理函数里能叫
pub fn note_stop() bool {
    if (stop_asked.is_set()) return false;
    stop_asked.set();
    return true;
}

// ---------------------------------------------------------------- 环境变量

// 环境变量 name 的值（新分配的一份，用完 mem.free）；没有这个变量是 null
pub fn env_var(a: mem.Allocator, name: []const u8) !?[]u8 {
    if (!valid_env_name(name)) return null;
    return os_env_var(a, name);
}

fn valid_env_name(name: []const u8) bool {
    return name.len != 0 and name.index_of_byte(0) == null and name.index_of_byte('=') == null;
}

// 这个用户放各个程序的配置的文件夹（新分配的一份，用完 mem.free；同 Go 的 os.UserConfigDir，2026-12-23 自己定的）：
// Windows 是 %APPDATA%，macOS 是 ~/Library/Application Support，别的系统看 XDG_CONFIG_HOME、没有就是 ~/.config。
// 程序在它下面用自己的名字建一个文件夹（连着名字一起要的是 path.app_dir(a, .config, "myapp")）。环境里没有这些变量（服务、容器里）是 null
@also_called("user_config_dir", "get_config_dir", "appdata")
pub fn config_dir(a: mem.Allocator) !?[]u8 {
    if (builtin.os == .windows) return env_var(a, "APPDATA");
    if (builtin.os != .macos) {
        if (try env_var(a, "XDG_CONFIG_HOME")) |xdg| {
            if (xdg.len != 0) return xdg;
            mem.free(a, xdg);
        }
    }
    const home = (try env_var(a, "HOME")) ?? return null;
    defer mem.free(a, home);
    if (home.len == 0) return null;
    if (builtin.os == .macos) return fmt.alloc_print(a, $"{home}/Library/Application Support");
    return fmt.alloc_print(a, $"{home}/.config");
}

/// 给子进程的环境（起进程的实现用）：这个进程的环境上改 changes 那几个，一项一个 "名字=值"。从 a 分配、不单独放：a 给一个区
pub fn child_env(a: mem.Allocator, changes: []const EnvVar) ![][]const u8 {
    for x in changes {
        if (!valid_env_name(x.name)) return error.invalid_argument;
        if (x.value) |v| { if (v.index_of_byte(0) != null) return error.invalid_argument; }
    }
    @allow(.deinit) // 在区里
    const mine = try environ(a);
    @allow(.deinit) // 交出去
    var out: RawList([]const u8) = .{};
    for entry in mine.list {
        const cut = entry.index_of_byte('=') ?? continue;
        if (last_change(changes, entry[0..cut]) == null) out.push(a, entry);
    }
    for x, k in changes, [0..) {
        const v = x.value ?? continue;
        if (last_change(changes, x.name).! == k) out.push(a, fmt.alloc_print(a, $"{x.name}={v}"));
    }
    return out.items;
}

// 改 name 的是第几个（写了几次的算最后那个）；没改它是 null。Windows 的环境变量名不分大小写
fn last_change(changes: []const EnvVar, name: []const u8) ?usize {
    var k = changes.len;
    while (k > 0) {
        k -= 1;
        const same = if (builtin.os == .windows) ascii.eql_ignore_case(changes[k].name, name)
            else changes[k].name == name;
        if (same) return k;
    }
    return null;
}

// 子进程的环境写成 CreateProcess 要的那种表（UTF-16，按名字排好，两个 0 结尾）：不经 spawn、自己调系统接口起进程的用（调试器）。
// 别的系统上是 error.unsupported
pub fn env_block(a: mem.Allocator, changes: []const EnvVar, out: *RawList(u16)) !void {
    return os_env_block(a, changes, out);
}

// 设这个进程的环境变量，之后起的子进程继承；value 是 null 时删掉。只想给某个子进程的用 Command.env。改的是整个进程的：别的线程同时读环境变量时不安全（同 C 的 setenv）
@also_called("setenv", "putenv", "set_var")
pub fn set_env(name: []const u8, value: ?[]const u8) !void {
    if (!valid_env_name(name)) return error.invalid_argument;
    if (value != null) {
        if (value.index_of_byte(0) != null) return error.invalid_argument;
    }
    return os_set_env(name, value);
}

// 这个进程的全部环境变量，一项一个 "名字=值"（同 Rust 的 env::vars；Windows 上 "=C:" 这类记各个盘的当前目录的隐藏项不算），用完 deinit
@also_called("env_vars", "env_all", "env_map", "vars", "environment", "get_env_vars", "list_env", "env")
pub fn environ(a: mem.Allocator) !Args {
    var bytes: RawList(u8) = .{};
    errdefer bytes.deinit(a);
    var ends: RawList(usize) = .{};
    defer ends.deinit(a);
    try os_environ(a, &bytes, &ends);
    const all = bytes.to_owned_slice(a);
    const list = mem.alloc(a, []const u8, ends.items.len / 2);
    for k in [0..list.len) { list[k] = all[ends.items[2 * k]..ends.items[2 * k + 1]]; }
    return .{ .list, .bytes = all };
}

import std.core.testing;
import ..fs.{blocking};

test "子进程的环境：改了的换掉、写两次的后面那个算、null 是去掉，别的照这个进程的；名字不对的报错" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    @allow(.deinit) // 在区里
    const mine = try environ(a);
    const all = try child_env(a, &.{
        .{ .name = "BASALT_CHILD_ENV", .value = "1" },
        .{ .name = "PATH", .value = null },
        .{ .name = "BASALT_CHILD_ENV", .value = "a=b" },
    });
    var found: usize = 0;
    for x in all {
        if (x == "BASALT_CHILD_ENV=a=b") found += 1;
        try #expect(!x.starts_with("PATH=") and !x.starts_with("Path=") and x != "BASALT_CHILD_ENV=1");
    }
    try #expect(found == 1);
    for x in mine.list { // 别的都在。不比个数：测试并行跑，别的测试会改 HOME、XDG_DATA_HOME（std/io/fs 的回收站）和 BASALT_ 开头的
        const name = x[0 .. x.index_of_byte('=') ?? x.len];
        if (name in .{ "PATH", "Path", "HOME", "XDG_DATA_HOME" } or name.starts_with("BASALT_")) continue;
        var kept = false;
        for y in all { kept = kept or x == y; }
        try #expect(kept);
    }
    for bad in [_]EnvVar{
        .{ .name = "", .value = null },
        .{ .name = "A=B", .value = "x" },
        .{ .name = "A", .value = "x\0y" }
    } {
        if (child_env(a, &.{bad})) |_| return error.invalid_argument else |e| try #expect(e == error.invalid_argument);
    }
}

test "命令太长：不是笼统的 system_resources" {
    const long = mem.alloc(testing.allocator(), u8, 3_000_000);
    defer mem.free(testing.allocator(), long);
    long.fill('x');
    if (run(blocking(), testing.allocator(), .{ .argv = &.{ "whoami", long } })) |r| {
        var got = r;
        got.deinit(testing.allocator());
        return error.should_not_start;
    } else |e| {
        try #expect(e == error.args_too_long);
    }
}

test "用户放配置的文件夹：有的话是个路径（服务、容器里可能没有）" {
    const a = testing.allocator();
    const dir = (try config_dir(a)) ?? return;
    defer mem.free(a, dir);
    try #expect(dir.len > 1 and (dir.index_of_byte('/') != null or dir.index_of_byte('\\') != null));
}

test "批处理那一行：参数里的命令、变量、引号夹带不进去；带换行的、脚本名字不对的起不了" {
    const a = testing.allocator();
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    const made: Fn([]const u8, []const []const u8) ![]const u8 = |script, given| => {
        out.clear();
        try append_batch_line(a, script, given, &out);
        return out.items[" /e:ON /v:OFF /d /c ".len..];
    };
    try #expect(try made("C:/a b/x.cmd", &.{ "one", "a b", "" }) == "\"\"C:\\a b\\x.cmd\" one \"a b\" \"\"\"");
    try #expect(try made("x.bat", &.{ "x&calc", "a|b", "^>" }) == "\"\"x.bat\" \"x&calc\" \"a|b\" \"^>\"\"");
    try #expect(try made("x.bat", &.{ "\"&calc", "%PATH%", "d\\" })
        == "\"\"x.bat\" \"\"\"&calc\" \"%%cd:~,%PATH%%cd:~,%\" \"d\\\\\"\"");
    try #expect_error(error.invalid_argument, made("x.bat", &.{"a\nb"}));
    for bad in [_][]const u8{ "x\".bat", "%x%.bat", "x^.cmd", "" } {
        try #expect_error(error.invalid_argument, made(bad, &.{}));
    }
    try #expect(is_batch("a/b.CMD")
        and is_batch("x.bat. ")
        and !is_batch("x.exe")
        and !is_batch(".bat")
        and !is_batch("bat"));
}
