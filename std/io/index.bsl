//*
输入输出（docs/std.md 第 3.3 节；std.io 包，std.md 第 0.3 节）：标准输出 / 错误 / 输入，print；转出 std.core.io 的 Writer / Reader 接口。
Io 接口、阻塞版和文件在 fs/（文件监视 fs/watch.bsl、文件缓存 fs/file_cache.bsl），网络在 net/，子进程在 process/（io.process.run / spawn），
时区的来源在 tz/；事件循环那一组在 event/：事件版（evented.bsl：IOCP / io_uring + 有栈协程）、一行起循环和 TCP 服务（serve.bsl：io.run、io.serve）、调度（sched.bsl）、确定性模拟（sim.bsl：虚拟时钟、
注入故障；simnet.bsl：模拟的网络和机器）、任务组（group.bsl）、协程用的锁和队列（locks.bsl）。Windows 的几个系统接口的声明在 win32.windows.bsl（各子文件夹的 Windows 实现引用）。
系统的密码学安全的随机数是 io.random_bytes（std.crypto 的 random_bytes 就是它）。
*//

import builtin;
import std.core.fmt;
import std.core.mem;
import std.core.text;
import std.heap;
import std.sys;
import std.thread.sync;

pub import std.core.io.{
    Writer, Reader, copy, Buffered, BufferedWriter, BufferedReader, BytesReader, BytesWriter,
    FixedWriter, ListWriter,
    Sink
};
pub import .fs.{
    Io, File, MappedFile, TempDir, LockKind, Stat, DirEntry, OpenOptions, Blocking, blocking, copy_file, read_file,
    write_file,
    write_atomic,
    AtomicFile,
    write_executable, exists, is_dir, is_file, walk, free_walk, glob, WalkEntry, walk_files, free_files, FoundFile,
    free_dir,
    run_blocking
};
pub import .fs.{Op, Req, Res, no_offset, FileReader, FileWriter, Input, open_input};
pub import .event.evented.{Evented, current, looping};
pub import .event.sim.{SimIo, Fault, FaultOp};
pub import .event.simnet.{SimHost};
pub import .net.{
    Address, Socket, TcpListener, TcpStream, UdpSocket, Datagram, LocalListener, LocalStream, lookup, connect,
    own_address, own_addresses, OwnAddress, LinkKind,
    Stream, stream
};
pub import .event.serve.{Connection, ServeOptions, Stop, run, serve, serve_on};
pub import .event.group.{Group, with_timeout, Future, future, select, Selectable};
pub import .fs;
pub import .process;
pub import .path;
pub import .system;
pub import .terminal;
pub import .event.retry.{Retry, retry};
pub import .event.locks.{Mutex, RwLock, Condition, Semaphore, Event, Barrier, Queue};
pub import .fs.ignore.{Ignore, walk_unignored};
pub import .fs.watch.{Watcher, Change, ChangeKind, WatchOptions};
pub import .fs.file_cache.{FileCache};
pub import .process.{Command, Child};
pub import .tz.{time_zone};

extern fn bs_write_stdout(ptr: [*]const u8, len: usize) void;
extern fn bs_flush_stdout() void;
extern fn bs_write_stderr(ptr: [*]const u8, len: usize) void;

// 直接读入（Windows 读标准输入的句柄，字节），不经 stdio：免得它预读下一条协议消息。读到头是 0，出错是 -1
extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn ReadFile(h: *anyopaque, p: [*]u8, n: u32, got: *u32, overlapped: ?*anyopaque) i32;
extern fn GetLastError() u32;

export fn bs_read_stdin(ptr: [*]u8, len: usize) isize {
    if (builtin.os == .windows) {
        const h = GetStdHandle(0xfffffff6) ?? return -1; // STD_INPUT_HANDLE
        var got: u32 = 0;
        if (GetConsoleMode(h, &got) != 0) return read_console(h, ptr[0..len]);
        if (ReadFile(h, ptr, #min(len, 0x40000000) as u32, &got, null) == 0)
            return if (GetLastError() == 109) 0 else -1; // ERROR_BROKEN_PIPE：写的一头关了
        return got as isize;
    }
    bs_flush_stdout(); // 问的话先让人看见（接在管道上的）
    return sys.posix.read_retry(0, ptr, len);
}

// 控制台里打的字按 UTF-16 读、转成 UTF-8（同 Rust、Python、Go）。ReadFile 给的是控制台输入代码页的字节，中文 Windows 上是
// GBK；把代码页设成 65001 也不行，有几代系统的 ReadFile 会把不是 ASCII 的字读成 0
const Typed = struct {
    mu: sync.Mutex = .{},
    rest: [4]u8 = undefined, // 一个字的几个字节要的人没收完（read_password 一个字节一个字节地要）
    len: usize = 0,
    high: u16 = 0, // 代理对的前一半先到了
};
var typed: Typed = .{};
const ReadControl = struct { size: u32 = 16, initial: u32 = 0, wake: u32 = 1 << 26, state: u32 = 0 }; // Ctrl+Z 不等回车

fn read_console(h: *anyopaque, out: []u8) isize {
    if (out.len == 0) return 0;
    const t = &typed;
    var g = t.mu.lock();
    defer g.deinit();
    var n: usize = 0;
    while (n == 0) {
        if (t.len != 0) {
            n = #min(out.len, t.len);
            mem.copy(out, t.rest[0..n]);
            mem.move(t.rest[0..], t.rest[n..t.len]);
            t.len -= n;
            break;
        }
        var wide: [512]u16 = undefined;
        var got: u32 = 0;
        var ctl = ReadControl{};
        if (ReadConsoleW(h, &wide, #max(1, #min(wide.len, out.len / 3)) as u32, &got, &ctl) == 0) return -1;
        const end = got != 0 and wide[got - 1] == 26; // Ctrl+Z：前面有字先给字，下一次再说到头了
        const words = wide[0..if (end) got - 1 else got];
        if (words.len == 0) return 0; // Ctrl+C 打断的也是
        for u in words {
            if (u >= 0xd800 and u < 0xdc00) { t.high = u; continue; }
            var c = u as u32;
            if (u >= 0xdc00 and u < 0xe000)
                c = if (t.high != 0) 0x10000 + ((t.high as u32 - 0xd800) << 10) + (c - 0xdc00) else 0xfffd;
            t.high = 0;
            var one: [4]u8 = undefined;
            const k = text.encode(c, &one);
            const fit = #min(k, out.len - n);
            mem.copy(out[n..], one[0..fit]);
            n += fit;
            for x in one[fit..k] { t.rest[t.len] = x; t.len += 1; }
        }
    }
    return n as isize;
}

/// 三个标准流
pub const StdStream = enum { stdin, stdout, stderr };

/// 接的是不是终端（不是管道、文件）
pub fn is_terminal(s: StdStream) bool {
    if (builtin.os == .windows) {
        var mode: u32 = 0;
        return GetConsoleMode(console_of(s) ?? return false, &mode) != 0;
    }
    return isatty(s as i32) == 1;
}

/// 往里写颜色（ANSI 转义序列）合不合适：是终端、TERM 不是 dumb。环境变量 NO_COLOR 有值就不要（https://no-color.org），
/// CLICOLOR_FORCE 有值（不是 0）就算不是终端也要。Windows 的老控制台要先打开才认转义序列，这里顺便开上，开不了的是不行
pub fn use_colors(s: StdStream) bool {
    if (env_is_set("NO_COLOR", "")) return false;
    if (env_is_set("CLICOLOR_FORCE", "0")) return true;
    if (!is_terminal(s)) return false;
    if (builtin.os == .windows) {
        const h = console_of(s) ?? return false;
        var mode: u32 = 0;
        _ = GetConsoleMode(h, &mode);
        return mode & 4 != 0 or SetConsoleMode(h, mode | 4) != 0; // ENABLE_VIRTUAL_TERMINAL_PROCESSING
    }
    return !env_equals("TERM", "dumb");
}

/// 本进程的一个标准流，当开着的文件：接给子进程用（它的输出写到我的标准错误：.stdout = .{ .file = io.std_file(.stderr) }）。
/// 自己写照旧用 io.stdout()、io.print——那边有缓冲，两样混着写先后会乱。别关它；没有这个流的（Windows 的窗口程序）拿着写是 error.closed
@also_called("stdout_file", "stderr_file", "stdin_file", "get_std_handle", "fileno")
pub fn std_file(s: StdStream) File {
    if (builtin.os != .windows) return .{ .handle = s as i64 };
    return .{ .handle = if (console_of(s)) |h| #int_from_ptr(h) as i64 else -1 };
}

fn console_of(s: StdStream) ?*anyopaque {
    return GetStdHandle(switch (s) { .stdin => 0xfffffff6, .stdout => 0xfffffff5, .stderr => 0xfffffff4 });
}

// 有值，而且不是 off
fn env_is_set(name: []const u8, off: []const u8) bool {
    const a = heap.gpa();
    const v = (process.env_var(a, name) catch null) ?? return false;
    defer mem.free(a, v);
    return v.len != 0 and v != off;
}

fn env_equals(name: []const u8, want: []const u8) bool {
    const a = heap.gpa();
    const v = (process.env_var(a, name) catch null) ?? return false;
    defer mem.free(a, v);
    return v == want;
}

extern fn GetConsoleMode(h: *anyopaque, mode: *u32) i32;
extern fn ReadConsoleW(h: *anyopaque, p: [*]u16, n: u32, got: *u32, ctl: ?*ReadControl) i32;
extern fn SetConsoleMode(h: *anyopaque, mode: u32) i32;
extern fn isatty(fd: i32) i32;

const Stdout = struct {
    pub fn write(self: *Stdout, bytes: []const u8) !void {
        _ = self;
        bs_write_stdout(bytes.ptr, bytes.len);
    }

    pub fn flush(self: *Stdout) !void {
        _ = self;
        bs_flush_stdout();
    }
};

const Stderr = struct {
    pub fn write(self: *Stderr, bytes: []const u8) !void {
        _ = self;
        bs_write_stderr(bytes.ptr, bytes.len);
    }
};

const Stdin = struct {
    pub fn read(self: *Stdin, buf: []u8) !usize {
        _ = self;
        const n = bs_read_stdin(buf.ptr, buf.len);
        if (n < 0) return error.read_failed;
        return n as usize;
    }
};

var stdout_state: Stdout = .{};
var stderr_state: Stderr = .{};
var stdin_state: Stdin = .{};

// 标准输出。接到终端时按行出去；接到管道、文件时攒着写，程序一歇下来（睡觉、读输入、事件循环没事做，Windows 上是十来毫秒）、
// 起子进程、写标准错误、退出以前出去；一直在算、又要人马上看见的调 flush
pub fn stdout() Writer {
    return &stdout_state as Writer;
}

// 标准错误（不带缓冲）
pub fn stderr() Writer {
    return &stderr_state as Writer;
}

// 标准输入（终端是一行一行来；要按行读包一层 BufferedReader）
pub fn stdin() Reader {
    return &stdin_state as Reader;
}

// 操作系统的密码学安全的随机数填满 buf（同 std.sys.random_bytes：按系统的实现在那里）。拿不到就停：没有随机数什么都不安全
pub fn random_bytes(buf: []u8) void {
    sys.random_bytes(buf);
}

/// 0 到 n - 1 之间随机一个，个个一样可能，猜不出来的那种（系统的密码学安全的随机数）：生成口令、验证码、抽奖用。
/// 模拟、洗牌这种要很多的用 std.core.random
@also_called(
    "randbelow", "random_int", "secure_random_int", "random_index", "arc4random_uniform", "random_uniform",
    "crypto_random_int", "rand_int"
)
pub fn random_below(n: usize) usize {
    if (n == 0) #panic("io.random_below(0): there's nothing to pick from");
    const most: u64 = 0xffff_ffff_ffff_ffff;
    const end = most - (most % n as u64 + 1) % n as u64; // 末尾不满一圈的不要，不然小的数多一点
    while (true) {
        const x = random_seed();
        if (x <= end) return (x % n as u64) as usize;
    }
}

// 系统给的一个 64 位随机数：给 std.core.random 当种子（`random.Random.init(io.random_seed())`：每次运行不一样的一串）
pub fn random_seed() u64 {
    var b: [8]u8 = undefined;
    sys.random_bytes(&b);
    var x: u64 = 0;
    for v in b { x = x << 8 | v; }
    return x;
}

// print / eprint 的一行先在栈上攒着、一次写出去：几个线程、几个进程一起打，不会穿插在一行中间，也少几次系统调用。
// 洞里又打了一行的，里面那行先出去。超过 1 KB 的分几次
const Line = struct {
    err: bool = false,
    len: usize = 0,
    buf: [1024]u8 = undefined,

    pub fn write(self: *Line, bytes: []const u8) !void {
        if (bytes.len > self.buf.len - self.len) self.send();
        if (bytes.len > self.buf.len) return self.out(bytes);
        mem.copy(self.buf[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
    }

    fn send(self: *Line) void {
        if (self.len != 0) self.out(self.buf[0..self.len]);
        self.len = 0;
    }

    fn out(self: *const Line, bytes: []const u8) void {
        if (self.err) bs_write_stderr(bytes.ptr, bytes.len) else bs_write_stdout(bytes.ptr, bytes.len);
    }
};

// 打到标准输出，不换行：io.print($"共 {n} 项\n")、io.print("abc")；写不进去时不往上交（同 Zig 的 std.debug.print）。
// 1 KB 以内一次写完：几个线程、进程一起打，不会穿插在一行中间
pub fn print(s: fmt.Interp) void {
    var line = Line{};
    defer line.send(); // 洞里的 try 会从这里返回
    #write(&line, s) catch {};
}

// 打到标准输出再换行
pub fn println(s: fmt.Interp) void {
    var line = Line{};
    defer line.send();
    #write(&line, s) catch {};
    line.write("\n") catch {};
}

// 打到标准错误，不换行（1 KB 以内一次写完，同 print）
pub fn eprint(s: fmt.Interp) void {
    var line = Line{ .err = true };
    defer line.send();
    #write(&line, s) catch {};
}

// 打到标准错误再换行
pub fn eprintln(s: fmt.Interp) void {
    var line = Line{ .err = true };
    defer line.send();
    #write(&line, s) catch {};
    line.write("\n") catch {};
}

// 整个进程的输出改道（常驻的服务把一次请求的输出转给客户端）：装上以后 io.print / eprint 和运行时的报错、panic 的话
// （没在按线程攒的线程上写的）都交给 sink(ctx, fd, 字节, 长度)，fd 是 1 标准输出、2 标准错误，不带缓冲；
// 几个线程同时写时 sink 自己加锁。给 null 拿掉、恢复写 C 的 stdio。C 库自己直接写标准输出的、子进程继承的句柄不经这里
pub const OutputSink = *fn (?*anyopaque, i32, [*]const u8, usize) void;

pub fn redirect_output(sink: ?OutputSink, ctx: ?*anyopaque) void {
    bs_set_output_sink(sink, ctx);
}

extern fn bs_set_output_sink(sink: ?OutputSink, ctx: ?*anyopaque) void;

test "random_below：都在范围里、每个都出得来；1 只有 0" {
    var seen: [6]u32 = #splat([6]u32, 0);
    for _ in [0..600) { seen[random_below(6)] += 1; }
    for n in seen { try #expect(n > 40 and n < 200); }
    try #expect(random_below(1) == 0);
}
