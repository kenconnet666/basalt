//*
输入输出（docs/std.md 第 3.3 节）：Writer / Reader 接口，标准输出 / 错误 / 输入，print。
带缓冲的在 buffered.bsl，读写内存的在 bytes.bsl；插值字符串 $"…" 交给 print / w.print 贴进来展开（syntax.md 第 15 节）。
Io 接口、阻塞版和文件在 fs.bsl，网络在 net.bsl，子进程在 process.bsl（io.process.run / spawn），
事件版在 evented.bsl（IOCP / io_uring + 有栈协程），确定性模拟（虚拟时钟、注入故障）在 sim.bsl，任务组在 group.bsl，协程用的锁和队列在 locks.bsl，文件监视在 watch.bsl。
系统的密码学安全的随机数是 io.random_bytes（std.crypto 的 random_bytes 就是它）。
*//

import builtin;
import std.core.fmt;
import std.core.posix;

pub import .buffered.{BufferedWriter, BufferedReader};
pub import .bytes.{BytesReader, FixedWriter, ListWriter};
pub import .fs.{Io, File, LockKind, Stat, DirEntry, OpenOptions, FsError, SpawnError, Canceled, Blocking, blocking, read_file, write_file, write_atomic, exists, is_dir, is_file, walk, free_walk, WalkEntry, free_dir, run_blocking};
pub import .fs.{Op, Req, Res, Pending, pending, sleep_op, futex_wait_op, run_blocking_op, no_offset};
pub import .evented.{Evented, current};
pub import .sim.{SimIo, Fault, FaultOp};
pub import .net.{Address, Socket, TcpListener, TcpStream, UdpSocket, Datagram, LocalListener, LocalStream, NetError, lookup, Stream, stream};
pub import .group.{Group, with_timeout, TimeoutError, Future, future, select, Selectable, all, any, Outputs, First};
pub import .process;
pub import .path;
pub import .locks.{Mutex, RwLock, Condition, Semaphore, Event, Barrier, Queue, Closed};
pub import .watch.{Watcher, Change, ChangeKind, WatchOptions};
pub import .file_cache.{FileCache};
pub import .process.{Command, Child, ProcessError};

// write_failed / read_failed：底下的读写出错；end_of_stream：要读满时先读完了；no_space：写进固定的缓冲放不下；
// out_of_memory：写进要分配的地方（ListWriter）要不到内存
pub const Error = error{ write_failed, read_failed, end_of_stream, no_space, out_of_memory };

// 能往里写字节的东西：有这个方法的类型都算（按结构满足），&x as Writer 转成接口值
pub const Writer = interface {
    // 全写进去
    fn write(self: *Self, bytes: []const u8) Error!void;

    // 自己缓冲着的都推出去（一路推到底：包着别的 Writer 的也让里面的 flush）；没有缓冲的不用写。
    // 交互的协议（LSP、MCP）每条消息写完调它：标准输出接到管道时 C 的 stdio 整块缓冲，不推对面就一直等
    fn flush(self: *Self) Error!void {
        _ = self;
    }

    // w.print($"…")：插值字符串展开成一串写入（贴进调用处）
    pub inline fn print(self: *const Self, s: fmt.Interp) Error!void {
        return #write(self.*, s);
    }
};

// 能从里面读字节的东西：有这个方法的类型都算，&x as Reader 转成接口值
pub const Reader = interface {
    // 读进 buf，返回读了几个；0 是读完了（buf 不空时）。读到的可能比 buf 少
    fn read(self: *Self, buf: []u8) Error!usize;

    // 读满 buf；没读满就完了是 error.end_of_stream
    pub fn read_exact(self: *Self, buf: []u8) Error!void {
        var got: usize = 0;
        while (got < buf.len) {
            const n = try self.read(buf[got..]);
            if (n == 0) return error.end_of_stream;
            got += n;
        }
    }
};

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

// 操作系统的密码学安全的随机数填满 buf：Windows 的 RtlGenRandom，别的系统经 std.core.posix.random（Linux / 安卓的 getrandom、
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
