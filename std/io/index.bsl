//*
输入输出（docs/std.md 第 3.3 节；std.io 包，std.md 第 0.3 节）：标准输出 / 错误 / 输入，print；转出 std.core.io 的 Writer / Reader 接口。
Io 接口、阻塞版和文件在 fs.bsl，网络在 net.bsl，子进程在 process.bsl（io.process.run / spawn），
事件版在 evented.bsl（IOCP / io_uring + 有栈协程），确定性模拟（虚拟时钟、注入故障）在 sim.bsl，任务组在 group.bsl，协程用的锁和队列在 locks.bsl，文件监视在 watch.bsl。
系统的密码学安全的随机数是 io.random_bytes（std.crypto 的 random_bytes 就是它）。
*//

import builtin;
import std.core.fmt;
import std.sys.posix;

pub import std.core.io.{Error, Writer, Reader, BufferedWriter, BufferedReader, BytesReader, FixedWriter, ListWriter};
pub import .fs.{Io, File, TempDir, LockKind, Stat, DirEntry, OpenOptions, FsError, SpawnError, Canceled, Blocking, blocking, read_file, write_file, write_atomic, exists, is_dir, is_file, walk, free_walk, WalkEntry, free_dir, run_blocking};
pub import .fs.{Op, Req, Res, Pending, pending, sleep_op, futex_wait_op, run_blocking_op, no_offset};
pub import .evented.{Evented, current};
pub import .sim.{SimIo, Fault, FaultOp};
pub import .net.{Address, Socket, TcpListener, TcpStream, UdpSocket, Datagram, LocalListener, LocalStream, NetError, lookup, Stream, stream};
pub import .group.{Group, with_timeout, TimeoutError, Future, future, select, Selectable, all, any, Outputs, First};
pub import .fs;
pub import .process;
pub import .path;
pub import .locks.{Mutex, RwLock, Condition, Semaphore, Event, Barrier, Queue, Closed};
pub import .watch.{Watcher, Change, ChangeKind, WatchOptions};
pub import .file_cache.{FileCache};
pub import .process.{Command, Child, ProcessError};
pub import .tz.{time_zone};

extern fn bs_write_stdout(ptr: [*]const u8, len: usize) void;
extern fn bs_flush_stdout() void;
extern fn bs_write_stderr(ptr: [*]const u8, len: usize) void;
extern fn bs_read_stdin(ptr: [*]u8, len: usize) isize;

const Stdout = struct {
    pub fn write(self: *Stdout, bytes: []const u8) Error!void {
        _ = self;
        bs_write_stdout(bytes.ptr, bytes.len);
    }

    pub fn flush(self: *Stdout) Error!void {
        _ = self;
        bs_flush_stdout();
    }
};

const Stderr = struct {
    pub fn write(self: *Stderr, bytes: []const u8) Error!void {
        _ = self;
        bs_write_stderr(bytes.ptr, bytes.len);
    }
};

const Stdin = struct {
    pub fn read(self: *Stdin, buf: []u8) Error!usize {
        _ = self;
        const n = bs_read_stdin(buf.ptr, buf.len);
        if (n < 0) return error.read_failed;
        return n as usize;
    }
};

var stdout_state: Stdout = .{};
var stderr_state: Stderr = .{};
var stdin_state: Stdin = .{};

// 标准输出（经 C 的 stdio：接到终端时按行出去，接到管道、文件时整块缓冲、程序结束时写完；要马上出去调 flush）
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

// 操作系统的密码学安全的随机数填满 buf：Windows 的 RtlGenRandom，别的系统经 std.sys.posix.random（Linux / 安卓的 getrandom、
// macOS 的 getentropy）。拿不到就停：没有随机数什么都不安全（2026-12-13 移植 macOS 时从 std.crypto 挪过来的）
pub fn random_bytes(buf: []u8) void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = #min(buf.len - done, 1 << 20);
        if (builtin.os == .windows) {
            if (RtlGenRandom(buf.ptr + done, n as u32) == 0) #panic("io.random_bytes: RtlGenRandom failed");
            done += n;
        } else {
            const got = posix.random(buf.ptr + done, n);
            if (got < 0) #panic("io.random_bytes: the system's random numbers failed");
            done += got as usize; // 被信号打断时是 0：再来
        }
    }
}

@link_name("SystemFunction036") extern fn RtlGenRandom(buf: [*]u8, len: u32) u8;

// 打到标准输出，不换行：io.print($"共 {n} 项\n")、io.print("abc")；写不进去时不往上交（同 Zig 的 std.debug.print）
pub inline fn print(s: fmt.Interp) void {
    #write(&stdout_state, s) catch {};
}

// 打到标准输出再换行
pub inline fn println(s: fmt.Interp) void {
    #write(&stdout_state, s) catch {};
    stdout_state.write("\n") catch {};
}

// 打到标准错误，不换行
pub inline fn eprint(s: fmt.Interp) void {
    #write(&stderr_state, s) catch {};
}

// 打到标准错误再换行
pub inline fn eprintln(s: fmt.Interp) void {
    #write(&stderr_state, s) catch {};
    stderr_state.write("\n") catch {};
}

// 整个进程的输出改道（常驻的服务把一次请求的输出转给客户端）：装上以后 io.print / eprint 和运行时的报错、panic 的话
// （没在按线程攒的线程上写的）都交给 sink(ctx, fd, 字节, 长度)，fd 是 1 标准输出、2 标准错误，不带缓冲；
// 几个线程同时写时 sink 自己加锁。给 null 拿掉、恢复写 C 的 stdio。C 库自己直接写标准输出的、子进程继承的句柄不经这里
pub const OutputSink = *fn (?*anyopaque, i32, [*]const u8, usize) void;

pub fn redirect_output(sink: ?OutputSink, ctx: ?*anyopaque) void {
    bs_set_output_sink(sink, ctx);
}

extern fn bs_set_output_sink(sink: ?OutputSink, ctx: ?*anyopaque) void;
