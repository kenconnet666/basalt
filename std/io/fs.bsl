//*
Io 接口（std.md 第 3.3 节）和阻塞版的实现：文件、计时、并发的两个原语（spawn 起一个并发单元、futex 等 / 叫醒，
io.Group 这些搭在它们上面）。等 IO 的代码显式收一个 Io，同一段代码跑在阻塞版和事件版（evented.bsl）上。

    const fs = io.blocking();
    const text = io.read_file(fs, a, "config.jsonc") catch |err| return err;
    const result = io.write_atomic(fs, a, "out.txt", text);
    mem.free(a, text);
    return result;

路径一律 UTF-8；Windows 上转成 UTF-16，绝对路径加 \\?\ 前缀（长路径）。大小、偏移都是 u64；读写被信号打断时内部重试。
还没做（std.md 第 3.3 节）：网络、进程、文件监视、文件锁、计时器、select / 取消 / 超时、事件版；Windows 上不成对的 UTF-16 文件名
（WTF-8）、符号链接的 .no_follow；write_atomic 在 Windows 上用 MoveFileExW（不是 ReplaceFileW）。
*//

import std.core.mem;
import std.core.fmt;
import std.heap;
import std.core.time;
import std.thread.sync;
import std.thread;
import std.core.co;
import std.core.collections;
import std.sys.posix;
import .process;

pub const FsError = error{ not_found, access_denied, already_exists, is_dir, not_dir, not_empty, no_space, invalid_path, read_failed, write_failed, out_of_memory, canceled, unsupported }; // unsupported：这个系统上还没做（macOS 的文件监视）

// 起不了新的并发单元（线程 / 协程）
pub const SpawnError = error{ system_resources, out_of_memory };

// 所在的并发单元被取消了（组被取消、超时）：正在等 / 以后要等的操作返回它，try 一路退出去
pub const Canceled = error{canceled};

pub const OpenOptions = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false, // 没有就建
    truncate: bool = false, // 打开时清空
    append: bool = false, // 写都接在末尾
    exclusive: bool = false, // 配 create：已经有了就是 already_exists
};

pub const LockKind = enum { shared, exclusive };

// 加文件锁（系统的）；wait 是 false 时拿不到马上给 false
fn lock_os(f: File, kind: LockKind, wait: bool) bool {
    return os_lock_os(f, kind, wait);
}

// 打开的文件：Windows 的 HANDLE、Linux 的 fd
pub const File = struct {
    handle: i64,

    pub fn read(self: File, io: Io, buf: []u8) FsError!usize {
        return io.read(self, buf);
    }

    pub fn write_all(self: File, io: Io, data: []const u8) FsError!void {
        var done: usize = 0;
        while (done < data.len) done += (io.write(self, data[done..]) catch |err| return err);
    }

    // 能 await 的写法（任务里用：const n = try await f.read_op(io, &buf)）
    pub fn read_op(self: File, io: Io, buf: []u8) Pending(FsError!usize) {
        return pending(io, FsError!usize, .{ .read = .{ .f = self, .buf, .offset = no_offset } });
    }

    pub fn write_op(self: File, io: Io, data: []const u8) Pending(FsError!usize) {
        return pending(io, FsError!usize, .{ .write = .{ .f = self, .data, .offset = no_offset } });
    }

    pub fn read_at_op(self: File, io: Io, buf: []u8, offset: u64) Pending(FsError!usize) {
        return pending(io, FsError!usize, .{ .read = .{ .f = self, .buf, .offset } });
    }

    pub fn write_at_op(self: File, io: Io, data: []const u8, offset: u64) Pending(FsError!usize) {
        return pending(io, FsError!usize, .{ .write = .{ .f = self, .data, .offset } });
    }

    // 整个文件的建议锁（advisory：别的也调 lock 的才挡得住）：exclusive 只有一个，shared 能有几个。等的时候经 run_blocking
    //（事件版不占事件循环）。Windows 是 LockFileEx（按句柄），Linux 是 flock（按打开的那一份；同一个进程里两次 open 也互斥）
    pub fn lock(self: File, io: Io, kind: LockKind) FsError!void {
        if (!io.lock_file(self, kind, true)) return error.access_denied;
    }

    // 不等：拿不到给 false
    pub fn try_lock(self: File, io: Io, kind: LockKind) bool {
        return io.lock_file(self, kind, false);
    }

    pub fn unlock(self: File, io: Io) void {
        io.unlock_file(self);
    }

    pub async fn write_all_op(self: File, io: Io, data: []const u8) co.Task(FsError!void) {
        var done: usize = 0;
        while (done < data.len) done += (await self.write_op(io, data[done..]) catch |err| return err);
    }

    pub fn close(self: File, io: Io) void {
        io.close(self);
    }
};

pub const Stat = struct {
    size: u64,
    is_dir: bool,
    modified_ns: i64, // Unix 时间（纳秒）
};

pub const DirEntry = struct {
    name: []u8, // 从调用方给的分配器分配
    is_dir: bool,
};

//*
IO 的接口。阻塞版 io.blocking()；事件版 io.Evented（一个线程上的事件循环，跑有栈协程和无栈任务）。
要等的操作只有一个入口 submit（见 Op）：下面 read、sleep 这些同步的写法和能 await 的写法（pending、各类型的 _op）都经它。
*//
pub const Io = interface {
    fn open(self: *Self, path: []const u8, opts: OpenOptions) FsError!File;
    fn close(self: *Self, f: File) void;
    // 交给它一个要等的操作：还在做（做完时叫醒 op.frame）返回 true；做完了（结果已经在 op.res 里）返回 false
    fn submit(self: *Self, op: *Op) bool;
    // 起一个并发的执行单元跑 start(ctx)（阻塞版一个线程、事件版一个有栈协程）；ctx 归调用方管，start 跑完以前别放。
    // 返回取消它用的句柄（事件版有，它做完以前有效；阻塞版是空：线程里的阻塞调用打不断）。带类型的用 io.Group
    fn spawn(self: *Self, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque;
    // 跑一个无栈任务（frame 是还没开始的任务的帧）：事件版交给循环（一个任务单元，只占帧），阻塞版一个线程跑完；
    // 根任务做完时调 done(ctx)（帧由它放）。返回取消用的句柄（同 spawn）
    fn spawn_task(self: *Self, frame: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque;
    // 取消 spawn / spawn_task 起的一个单元：它正在等的、以后要等的操作返回 error.canceled（已经做完的照常返回结果）
    fn cancel(self: *Self, unit: *anyopaque) void;
    // 叫醒等 addr 的（1 个或者全部）
    fn futex_wake(self: *Self, addr: *const u32, all: bool) void;
    // 不用等的网络、监视、进程的操作（net.bsl、watch.bsl、process.bsl 经它们）
    fn tcp_listen(self: *Self, addr: Address) NetError!Socket;
    fn local_listen(self: *Self, path: []const u8) NetError!Socket;
    fn udp_bind(self: *Self, addr: Address) NetError!Socket;
    fn close_socket(self: *Self, s: Socket) void;
    // 文件监视（watch.bsl）的句柄；关用 close
    fn watch_open(self: *Self, path: []const u8) FsError!i64;
    // 起子进程（process.bsl；管道的父进程这头用 read / write / close）
    fn process_spawn(self: *Self, cmd: *const Command) ProcessError!Child;
    // 结束子进程和它起的进程
    fn process_kill(self: *Self, c: *Child) void;

    // ---- 要等的操作的同步写法（经 submit：事件版在协程里让出、阻塞版阻塞）

    // 交一个操作、等它做完，给出结果
    pub fn perform(self: *Self, req: Req) Res {
        var op = Op{ .req };
        _ = self.submit(&op);
        return op.res;
    }

    // 读进 buf，返回读了几个（0 是读完了）
    pub fn read(self: *Self, f: File, buf: []u8) FsError!usize {
        return self.perform(.{ .read = .{ .f, .buf, .offset = no_offset } }).n;
    }

    // 写一些，返回写了几个
    pub fn write(self: *Self, f: File, data: []const u8) FsError!usize {
        return self.perform(.{ .write = .{ .f, .data, .offset = no_offset } }).n;
    }

    pub fn read_at(self: *Self, f: File, buf: []u8, offset: u64) FsError!usize {
        return self.perform(.{ .read = .{ .f, .buf, .offset } }).n;
    }

    pub fn write_at(self: *Self, f: File, data: []const u8, offset: u64) FsError!usize {
        return self.perform(.{ .write = .{ .f, .data, .offset } }).n;
    }

    // ---- 没有异步的系统接口的几样：接口的方法，默认事件版交给常驻线程（run_blocking）、阻塞版就地做；
    // io.SimIo 换成内存里的文件系统（所以要经接口，不直接调系统）

    fn stat(self: *Self, path: []const u8) FsError!Stat {
        return run_blocking(self as Io, stat_path, .{path});
    }

    // 删文件或空目录（目录不空是 not_empty）
    fn delete(self: *Self, path: []const u8) FsError!void {
        return run_blocking(self as Io, delete_path, .{path});
    }

    // 修改时间改成现在（不改内容；按用到的先后清缓存的那类用）
    fn touch(self: *Self, path: []const u8) FsError!void {
        return run_blocking(self as Io, touch_path, .{path});
    }

    // 改名（目标已经有了就换掉）
    fn rename(self: *Self, from: []const u8, to: []const u8) FsError!void {
        return run_blocking(self as Io, rename_path, .{ from, to });
    }

    fn make_dir(self: *Self, path: []const u8) FsError!void {
        return run_blocking(self as Io, make_dir_path, .{path});
    }

    // 目录里的条目（不含 . 和 ..）；名字从 a 分配，用完 free_dir
    fn read_dir(self: *Self, a: mem.Allocator, path: []const u8) FsError![]DirEntry {
        return run_blocking(self as Io, read_dir_path, .{ a, path });
    }

    // 文件的建议锁（File.lock / try_lock 经它）：wait 时等到拿到（经 run_blocking，事件版不占循环），不等时拿不到给 false
    fn lock_file(self: *Self, f: File, kind: LockKind, wait: bool) bool {
        if (!wait) return lock_os(f, kind, false);
        return run_blocking(self as Io, lock_os, .{ f, kind, true });
    }

    fn unlock_file(self: *Self, f: File) void {
        _ = self;
        os_unlock_file(f);
    }

    // 建目录，连上面缺的几层；已经有了不算错（同 mkdir -p、Zig 的 makePath）
    pub fn make_path(self: *Self, path: []const u8) FsError!void {
        for i in [0 .. path.len + 1) {
            if (i == 0 or !(i == path.len or path[i] == '/' or path[i] == '\\')) continue;
            if (path[i - 1] == ':') continue; // C: 这样的盘符
            self.make_dir(path[0..i]) catch |e| {
                if (e != error.already_exists) return e;
            };
        }
    }

    // 删掉整个目录树（文件也行）；不在了不算错（同 rm -rf、Zig 的 deleteTree）。a 只在读目录时临时用
    pub fn delete_tree(self: *Self, a: mem.Allocator, path: []const u8) FsError!void {
        const entries = self.read_dir(a, path) catch |e| {
            if (e == error.not_found) return;
            if (e == error.not_dir) return self.delete(path); // 是文件
            return e;
        };
        const removed = self.delete_entries(a, path, entries);
        free_dir(a, entries);
        removed catch |err| return err;
        self.delete(path) catch |e| {
            if (e != error.not_found) return e;
        };
    }

    fn delete_entries(self: *Self, a: mem.Allocator, path: []const u8, entries: []DirEntry) FsError!void {
        for e in entries {
            const child = join_rel(a, path, e.name) catch return error.out_of_memory;
            const removed = if (e.is_dir) self.delete_tree(a, child) else self.delete(child);
            mem.free(a, child);
            removed catch |err| return err;
        }
    }

    // 睡 d（被取消时提前醒、返回 error.canceled）
    pub fn sleep(self: *Self, d: time.Duration) Canceled!void {
        if (self.perform(.{ .sleep = d }).is_canceled()) return error.canceled;
    }

    // 等 *addr 不是 expect 了或者被叫醒（可能假醒，调用方再查）；不响应取消
    pub fn futex_wait(self: *Self, addr: *const u32, expect: u32) void {
        _ = self.perform(.{ .futex_wait = .{ .addr, .expect } });
    }

    pub fn tcp_accept(self: *Self, l: Socket) NetError!Socket {
        return self.perform(.{ .accept = l }).sock;
    }

    pub fn tcp_connect(self: *Self, addr: Address) NetError!Socket {
        return self.perform(.{ .connect = addr }).sock;
    }

    // 收进 buf，返回收了几个（0 是对方关了）
    pub fn sock_recv(self: *Self, s: Socket, buf: []u8) NetError!usize {
        return self.perform(.{ .recv = .{ .s, .buf } }).sent;
    }

    // 发一些，返回发了几个
    pub fn sock_send(self: *Self, s: Socket, data: []const u8) NetError!usize {
        return self.perform(.{ .send = .{ .s, .data } }).sent;
    }

    pub fn local_accept(self: *Self, l: Socket) NetError!Socket {
        return self.perform(.{ .local_accept = l }).sock;
    }

    pub fn local_connect(self: *Self, path: []const u8) NetError!Socket {
        return self.perform(.{ .local_connect = path }).sock;
    }

    pub fn udp_send_to(self: *Self, s: Socket, data: []const u8, to: Address) NetError!usize {
        return self.perform(.{ .send_to = .{ .s, .data, .to } }).sent;
    }

    pub fn udp_recv_from(self: *Self, s: Socket, buf: []u8) NetError!Datagram {
        return self.perform(.{ .recv_from = .{ .s, .buf } }).dgram;
    }

    // 读一批原始的文件变化（0 是系统的缓冲满了）
    pub fn watch_read(self: *Self, h: i64, buf: []u8, recursive: bool) FsError!usize {
        return self.perform(.{ .watch_read = .{ .h, .buf, .recursive } }).n;
    }

    // 在另一个线程上跑 start(ctx)，跑完再回来（事件版让出等它、不卡循环；阻塞版就在调用的线程上跑）。平常用 io.run_blocking
    pub fn call_blocking(self: *Self, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
        _ = self.perform(.{ .call = .{ .start, .ctx } });
    }

    // 等子进程结束、收掉它，返回退出码（不响应取消）
    pub fn process_wait(self: *Self, c: *Child) u32 {
        return self.perform(.{ .process_wait = c }).exit;
    }
};

// ---------------------------------------------------------------- 操作

//*
一个要等的 IO 操作：要做什么、做完的结果、谁 await 它、实现私用的一块。Io.submit 收它：
- frame 是空（同步的写法 io.read 这些）：在调用的地方等完——事件版在协程里让出、不在协程里阻塞地做；阻塞版直接做；
- frame 是无栈协程的帧（await 一个 Pending 时它的 await_suspend 填）：事件版在它的循环跑的任务里时交给系统、返回 true，
  做完时把这个帧放回就绪队列；别处（有栈协程里、循环外、阻塞版）照同步的做、返回 false（不挂起）。
所以能 await 的写法在哪都能用：循环里的任务挂起帧、有栈协程里停协程、别处阻塞。Op 等完以前不能挪（OVERLAPPED 这些在 sys 里）
*//
pub const Op = struct {
    req: Req,
    res: Res = .done,
    frame: ?*anyopaque = null,
    sys: OpSys = undefined,
};

// 顺序读写：接着文件的位置（不给偏移）
pub const no_offset: u64 = 0xFFFFFFFFFFFFFFFF;

pub const Req = union(enum) {
    sleep: time.Duration,
    futex_wait: FutexReq,
    read: ReadReq, // 偏移是 no_offset 时顺序读
    write: WriteReq,
    accept: Socket, // TCP
    connect: Address,
    recv: RecvReq,
    send: SendReq,
    local_accept: Socket,
    local_connect: []const u8,
    send_to: SendToReq,
    recv_from: RecvReq,
    watch_read: WatchReq,
    process_wait: *Child,
    call: CallReq, // 交给另一个线程跑 start(ctx)
};

pub const FutexReq = struct { addr: *const u32, expect: u32 };
pub const ReadReq = struct { f: File, buf: []u8, offset: u64 };
pub const WriteReq = struct { f: File, data: []const u8, offset: u64 };
pub const RecvReq = struct { s: Socket, buf: []u8 };
pub const SendReq = struct { s: Socket, data: []const u8 };
pub const SendToReq = struct { s: Socket, data: []const u8, to: Address };
pub const WatchReq = struct { h: i64, buf: []u8, recursive: bool };
pub const CallReq = struct { start: *fn (?*anyopaque) void, ctx: ?*anyopaque };

pub const Res = union(enum) {
    done, // 没有结果的（futex_wait、call）、睡够了
    canceled, // 睡的时候被取消了
    n: FsError!usize, // 文件的读写、watch_read
    sent: NetError!usize, // 套接字的收发
    sock: NetError!Socket, // accept / connect
    dgram: NetError!Datagram,
    exit: u32, // 子进程的退出码

    pub fn is_canceled(self: Res) bool {
        return switch (self) {
            .canceled => true,
            else => false,
        };
    }
};

// 实现私用的一块（事件版的 EvOp 放在这：OVERLAPPED、叫醒谁、地址的缓冲）
pub const OpSys = struct { words: [56]u64 };

// await 一个操作：await_suspend 填上自己的帧交给 Io，await_resume 按 R 取结果（R 是同步写法的返回类型）
pub const Pending(R: type) = struct {
    io: Io,
    op: Op,

    pub fn await_suspend(self: *Self, h: *anyopaque) bool {
        self.op.frame = h;
        return self.io.submit(&self.op);
    }

    pub fn await_resume(self: *Self) R {
        const r = self.op.res;
        if (R == Canceled!void) {
            if (r.is_canceled()) return error.canceled;
            return;
        } else if (R == FsError!usize) {
            return r.n;
        } else if (R == NetError!usize) {
            return r.sent;
        } else if (R == NetError!Socket) {
            return r.sock;
        } else if (R == NetError!TcpStream) {
            return TcpStream{ .sock = r.sock catch |err| return err };
        } else if (R == NetError!LocalStream) {
            return LocalStream{ .sock = r.sock catch |err| return err };
        } else if (R == NetError!Datagram) {
            return r.dgram;
        } else if (R == u32) {
            return r.exit;
        } else if (R == void) {
            return;
        } else {
            #compile_error("io.Pending: no operation gives this type");
        }
    }
};

// 能 await 的一个操作：await io.pending(fs, FsError!usize, .{ .read = … })；平常用各类型的 _op（File.read_op、io.sleep_op……）
pub fn pending(io: Io, R: type, req: Req) Pending(R) {
    return .{ .io, .op = .{ .req } };
}

// 能 await 的 sleep
pub fn sleep_op(io: Io, d: time.Duration) Pending(Canceled!void) {
    return pending(io, Canceled!void, .{ .sleep = d });
}

// 能 await 的 futex_wait（io.Mutex 这些的 _op 版搭在它上面）
pub fn futex_wait_op(io: Io, addr: *const u32, expect: u32) Pending(void) {
    return pending(io, void, .{ .futex_wait = .{ .addr, .expect } });
}

// 能 await 的 run_blocking：f(args…) 交给另一个线程跑，任务挂起等它（事件版；别处就地跑）
pub fn run_blocking_op(io: Io, f: $F, args: $A) BlockingPending(F, A) {
    return .{ .io = io, .job = .{ .f = f, .args = args, .result = undefined }, .op = undefined };
}

pub const BlockingPending(F: type, A: type) = struct {
    io: Io,
    job: Blocked(F, A),
    op: Op,

    // job 的地址要是放进帧以后的这一份：交出去时再填 call
    pub fn await_suspend(self: *Self, h: *anyopaque) bool {
        self.op = .{ .req = .{ .call = .{ .start = Blocked(F, A).entry, .ctx = &self.job } }, .frame = h };
        return self.io.submit(&self.op);
    }

    pub fn await_resume(self: *Self) #return_type(F) {
        return self.job.result;
    }
};

// 阻塞地做一个操作：阻塞版的 submit；事件版在循环外、交给常驻线程时也用
pub fn do_blocking(req: Req) Res {
    switch (req) {
        .sleep => |d| {
            sleep_thread(d);
            return .done;
        },
        .futex_wait => |w| {
            _ = sync.futex_wait(w.addr, w.expect, null);
            return .done;
        },
        .read => |r| return .{ .n = if (r.offset == no_offset) read_sync(r.f, r.buf) else read_at_sync(r.f, r.buf, r.offset) },
        .write => |w| return .{ .n = if (w.offset == no_offset) write_sync(w.f, w.data) else write_at_sync(w.f, w.data, w.offset) },
        .accept => |l| return .{ .sock = tcp_accept_sync(l) },
        .connect => |a| return .{ .sock = tcp_connect_sync(a) },
        .recv => |r| return .{ .sent = recv_sync(r.s, r.buf) },
        .send => |s| return .{ .sent = send_sync(s.s, s.data) },
        .local_accept => |l| return .{ .sock = local_accept_sync(l) },
        .local_connect => |p| return .{ .sock = local_connect_sync(p) },
        .send_to => |s| return .{ .sent = send_to_sync(s.s, s.data, s.to) },
        .recv_from => |r| return .{ .dgram = recv_from_sync(r.s, r.buf) },
        .watch_read => |w| return .{ .n = watch_read_sync(w.h, w.buf, w.recursive) },
        .process_wait => |c| return .{ .exit = wait_blocking(c) },
        .call => |c| {
            c.start(c.ctx);
            return .done;
        },
    }
}

// 这个操作响应取消吗：等 futex、call、等子进程的不响应（事件版、模拟的调度共用，sched.bsl）
pub fn cancelable(req: Req) bool {
    return switch (req) {
        .futex_wait, .call, .process_wait => false,
        else => true,
    };
}

// 所在的单元被取消了时这个操作给的结果（futex_wait、call、process_wait 不响应取消，不会走到这）
pub fn canceled_res(req: Req) Res {
    return switch (req) {
        .sleep => .canceled,
        .read, .write, .watch_read => .{ .n = error.canceled },
        .recv, .send, .send_to => .{ .sent = error.canceled },
        .accept, .connect, .local_accept, .local_connect => .{ .sock = error.canceled },
        .recv_from => .{ .dgram = error.canceled },
        else => .done,
    };
}

// ---------------------------------------------------------------- 在 Io 上的辅助

// 在另一个线程上跑 f(args…) 拿它的返回值：事件版让出协程等它（调 SQLite 这类阻塞的 C 库、DNS 不卡事件循环），阻塞版就地跑。
// 参数拷进去；等的时候不响应取消（另一个线程上的函数打不断）
pub fn run_blocking(io: Io, f: $F, args: $A) #return_type(F) {
    var job = Blocked(F, A){ .f, .args, .result = undefined };
    io.call_blocking(Blocked(F, A).entry, &job);
    return job.result;
}

const Blocked(F: type, A: type) = struct {
    f: F,
    args: A,
    result: #return_type(F),

    fn entry(p: ?*anyopaque) void {
        const self = p.? as *Self;
        if (#return_type(F) == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
        }
    }
};

// 打开成功才调用回调，返回成功或错误时都先关文件。回调借用文件，不能自行关闭或带到外面。
pub fn with_open(io: Io, path: []const u8, options: OpenOptions, body: Fn(File) FsError!void) FsError!void {
    const file = io.open(path, options) catch |err| return err;
    const result = body(file);
    io.close(file);
    return result;
}

// 整个文件读进来（从 a 分配）
pub fn read_file(io: Io, a: mem.Allocator, path: []const u8) FsError![]u8 {
    var out: collections.List(u8) = .{};
    with_open(io, path, .{}, |f| => {
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = io.read(f, &buf) catch |err| return err;
            if (n == 0) break;
            out.append_slice(a, buf[0..n]) catch return error.out_of_memory;
        }
    }) catch |err| {
        out.deinit(a);
        return err;
    };
    return out.to_owned_slice(a) catch {
        out.deinit(a);
        return error.out_of_memory;
    };
}

// 写整个文件（没有就建、有就清空）
pub fn write_file(io: Io, path: []const u8, data: []const u8) FsError!void {
    return with_open(io, path, .{ .read = false, .write = true, .create = true, .truncate = true }, |f| => f.write_all(io, data));
}

// 路径在不在 / 是不是目录 / 是不是文件：stat 不出来的都当不在（要分清没有和没权限、读不了的直接用 io.stat）
pub fn exists(io: Io, path: []const u8) bool {
    _ = io.stat(path) catch return false;
    return true;
}

pub fn is_dir(io: Io, path: []const u8) bool {
    const s = io.stat(path) catch return false;
    return s.is_dir;
}

pub fn is_file(io: Io, path: []const u8) bool {
    const s = io.stat(path) catch return false;
    return !s.is_dir;
}

// walk 的 skip 看到的一项：相对 root 的路径（分隔符是 /）、名字、是不是文件夹
pub const WalkEntry = struct {
    path: []const u8,
    name: []const u8,
    is_dir: bool,
};

// 文件夹 root 下所有的文件（递归，同 Zig 的 Dir.walk；2026-12-13 从编译器里收拢来的：explain、fmt / fix、包的哈希各写过一份）：
// 给相对 root 的路径（分隔符是 /），按字节的字典序排好；skip 给 true 的不要（文件夹就整个不进去）。root 读不了是错误，
// 里面读不了的文件夹跳过。结果和每个路径都从 a 分配（free_walk 放）
pub fn walk(io: Io, a: mem.Allocator, root: []const u8, skip: ?*fn (WalkEntry) bool) FsError![][]u8 {
    var out: collections.List([]u8) = .{};
    walk_into(io, a, root, "", skip, &out) catch |err| {
        discard_walk(a, &out);
        return err;
    };
    out.items.sort();
    return out.to_owned_slice(a) catch {
        discard_walk(a, &out);
        return error.out_of_memory;
    };
}

fn discard_walk(a: mem.Allocator, out: *collections.List([]u8)) void {
    for p in out.items { mem.free(a, p); }
    out.deinit(a);
}

pub fn free_walk(a: mem.Allocator, paths: [][]u8) void {
    for p in paths { mem.free(a, p); }
    mem.free(a, paths);
}

fn walk_into(io: Io, a: mem.Allocator, root: []const u8, rel: []const u8, skip: ?*fn (WalkEntry) bool, out: *collections.List([]u8)) FsError!void {
    const dir = if (rel.len == 0) (mem.dupe(a, u8, root) catch |err| return err) else join_rel(a, root, rel) catch return error.out_of_memory;
    const listing = io.read_dir(a, dir);
    mem.free(a, dir);
    const entries = listing catch |e| {
        if (rel.len == 0) return e;
        return;
    };
    const result = walk_entries(io, a, root, rel, skip, out, entries);
    free_dir(a, entries);
    return result;
}

fn walk_entries(io: Io, a: mem.Allocator, root: []const u8, rel: []const u8, skip: ?*fn (WalkEntry) bool, out: *collections.List([]u8), entries: []DirEntry) FsError!void {
    for e in entries {
        const path = (if (rel.len == 0) mem.dupe(a, u8, e.name) else join_rel(a, rel, e.name)) catch return error.out_of_memory;
        if (skip) |f| {
            if (f(.{ .path, .name = e.name, .is_dir = e.is_dir })) {
                mem.free(a, path);
                continue;
            }
        }
        if (e.is_dir) {
            const nested = walk_into(io, a, root, path, skip, out);
            mem.free(a, path);
            nested catch |err| return err;
        } else {
            out.push(a, path) catch {
                mem.free(a, path);
                return error.out_of_memory;
            };
        }
    }
}

fn join_rel(a: mem.Allocator, x: []const u8, y: []const u8) mem.Error![]u8 {
    const sep = if (x.ends_with("/") or x.ends_with("\\")) "" else "/";
    const out = mem.alloc(a, u8, x.len + sep.len + y.len) catch |err| return err;
    mem.copy(out, x);
    mem.copy(out[x.len..], sep);
    mem.copy(out[x.len + sep.len ..], y);
    return out;
}

// 原子地替换：同目录写一个临时文件，再改名换掉（编辑器、热重载读的时候读不到写了一半的）
// 临时文件的编号：几个线程 / 进程同时写同一个文件时各用各的临时文件（只差在换上去的先后）
var tmp_serial: u64 = 0;

pub fn write_atomic(io: Io, a: mem.Allocator, path: []const u8, data: []const u8) FsError!void {
    // 临时文件名：路径.bs-tmp-<时间和编号的十六进制>（同一个路径几个写的同时写也不撞）
    const unique = time.Instant.now().ns ^ (#atomic_rmw(&tmp_serial, .add, 1, .relaxed) *% 0x9E3779B97F4A7C15);
    const suffix = ".bs-tmp-";
    const tmp = mem.alloc(a, u8, path.len + suffix.len + 16) catch return error.out_of_memory;
    mem.copy(tmp[0..path.len], path);
    mem.copy(tmp[path.len..], suffix);
    for k in [0..16) { tmp[path.len + suffix.len + k] = "0123456789abcdef"[((unique >> (60 - 4 * (k as u6))) & 0xf) as usize]; }
    const result = replace_file(io, tmp, path, data);
    mem.free(a, tmp);
    return result;
}

fn replace_file(io: Io, tmp_path: []const u8, path: []const u8, data: []const u8) FsError!void {
    write_file(io, tmp_path, data) catch |err| return err;
    io.rename(tmp_path, path) catch |e| {
        io.delete(tmp_path) catch {};
        return e;
    };
}

// 放掉 read_dir 给的
pub fn free_dir(a: mem.Allocator, entries: []DirEntry) void {
    for e in entries { mem.free(a, e.name); }
    mem.free(a, entries);
}

// ---------------------------------------------------------------- 阻塞版

pub const Blocking = struct {
    pub fn open(self: *Blocking, path: []const u8, opts: OpenOptions) FsError!File {
        _ = self;
        return open_file(path, opts, false);
    }

    pub fn close(self: *Blocking, f: File) void {
        _ = self;
        close_file(f);
    }

    // 就地做完（不会挂起）
    pub fn submit(self: *Blocking, op: *Op) bool {
        _ = self;
        op.res = do_blocking(op.req);
        return false;
    }

    // 一个新线程（跑完自己收拾）；没有取消用的句柄
    pub fn spawn(self: *Blocking, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        _ = self;
        var t = thread.spawn(heap.gpa(), .{}, call_start, .{ start, ctx }) catch |err| return err;
        t.detach();
        return null;
    }

    // 一个新线程把任务跑完：阻塞版里 await 一个操作就地做完、不挂起，一次恢复就跑到底
    pub fn spawn_task(self: *Blocking, frame: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        _ = self;
        var t = thread.spawn(heap.gpa(), .{}, run_task, .{ frame, done, ctx }) catch |err| return err;
        t.detach();
        return null;
    }

    // 阻塞版不会拿到句柄（spawn 给的是空）
    pub fn cancel(self: *Blocking, unit: *anyopaque) void {
        _ = self;
        _ = unit;
    }

    pub fn futex_wake(self: *Blocking, addr: *const u32, all: bool) void {
        _ = self;
        sync.futex_wake(addr, all);
    }

    pub fn tcp_listen(self: *Blocking, addr: Address) NetError!Socket {
        _ = self;
        return tcp_listen_sync(addr);
    }

    pub fn local_listen(self: *Blocking, path: []const u8) NetError!Socket {
        _ = self;
        return local_listen_sync(path);
    }

    pub fn udp_bind(self: *Blocking, addr: Address) NetError!Socket {
        _ = self;
        return udp_bind_sync(addr);
    }

    pub fn close_socket(self: *Blocking, s: Socket) void {
        _ = self;
        close_sock(s);
    }

    pub fn watch_open(self: *Blocking, path: []const u8) FsError!i64 {
        _ = self;
        return watch_open_path(path, false);
    }

    pub fn process_spawn(self: *Blocking, cmd: *const Command) ProcessError!Child {
        _ = self;
        return spawn_child(cmd, false);
    }

    pub fn process_kill(self: *Blocking, c: *Child) void {
        _ = self;
        kill_child(c);
    }
};

fn run_task(frame: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    #coro_resume(frame);
    if (!#coro_done(frame)) #panic("io.Blocking: a task suspended on something that isn't an io operation");
    done(ctx);
}

fn call_start(start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    start(ctx);
}

// 让当前线程睡 d（阻塞版的 sleep；事件版在协程外面时也用）
pub fn sleep_thread(d: time.Duration) void {
    os_sleep_thread(d);
}

var blocking_state: Blocking = .{};

// 阻塞版的 Io（读写直接阻塞调用的线程）
pub fn blocking() Io {
    return &blocking_state as Io;
}

// ---------------------------------------------------------------- 两个版本共用的同步实现（事件版在循环外、交给常驻线程时也用）
// 按系统的实现在 fs_os.windows.bsl / fs_os.posix.bsl（os_ 开头的，build.md 第 1 节的按目标挑实现）

pub fn close_file(f: File) void {
    os_close_file(f);
}

pub fn read_sync(f: File, buf: []u8) FsError!usize {
    return os_read_sync(f, buf);
}

pub fn write_sync(f: File, data: []const u8) FsError!usize {
    return os_write_sync(f, data);
}

pub fn read_at_sync(f: File, buf: []u8, offset: u64) FsError!usize {
    return os_read_at_sync(f, buf, offset);
}

pub fn write_at_sync(f: File, data: []const u8, offset: u64) FsError!usize {
    return os_write_at_sync(f, data, offset);
}

// 打开：overlapped 是 Windows 的 FILE_FLAG_OVERLAPPED（事件版接 IOCP；这样的句柄没有文件位置，读写都要给偏移）
pub fn open_file(path: []const u8, opts: OpenOptions, overlapped: bool) FsError!File {
    return os_open_file(path, opts, overlapped);
}

pub fn stat_path(path: []const u8) FsError!Stat {
    return os_stat_path(path);
}

pub fn touch_path(path: []const u8) FsError!void {
    return os_touch_path(path);
}

pub fn delete_path(path: []const u8) FsError!void {
    return os_delete_path(path);
}

pub fn rename_path(from: []const u8, to: []const u8) FsError!void {
    return os_rename_path(from, to);
}

// ---------------------------------------------------------------- 临时文件夹

// 一个新的、只给这次用的临时文件夹：系统的临时目录（process.temp_dir）下的 <prefix>-<16 位随机的十六进制>。
// 测试写文件用：几个测试程序同时跑（CI 的工作树和主目录同时测）也撞不上同一个文件夹（同 Go 的 os.MkdirTemp、Rust 的 tempfile::TempDir；
// 2026-12-14 以前各个测试写固定的名字）。deinit 连里面的一起删掉；path 的分隔符是 /（放进 JSON、URI 不用再转）
//
//     var tmp = try io.TempDir.create(a, "lsp-test");
//     tmp.deinit();
//     const f = try tmp.file(al, "main.bsl");
pub const TempDir = struct {
    a: mem.Allocator,
    path: []u8,

    pub fn create(a: mem.Allocator, prefix: []const u8) FsError!TempDir {
        const base = process.temp_dir(a) catch return error.out_of_memory;
        var bytes: [8]u8 = undefined;
        random_bytes(&bytes);
        var tag: u64 = 0;
        for b in bytes { tag = (tag << 8) | b; }
        const made = fmt.alloc_print(a, $"{base}/{prefix}-{tag:016x}");
        mem.free(a, base);
        const path = made catch return error.out_of_memory;
        for *ch in path {
            if (ch.* == '\\') ch.* = '/';
        }
        make_dir_path(path) catch |err| {
            mem.free(a, path);
            return err;
        };
        return .{ .a, .path };
    }

    pub fn deinit(self: *TempDir) void {
        var blk = blocking();
        blk.delete_tree(self.a, self.path) catch {};
        mem.free(self.a, self.path);
    }

    // 里面叫 name 的那个的路径（从 a 分配）
    pub fn file(self: *const TempDir, a: mem.Allocator, name: []const u8) mem.Error![]u8 {
        return fmt.alloc_print(a, $"{self.path}/{name}");
    }
};

pub fn make_dir_path(path: []const u8) FsError!void {
    return os_make_dir_path(path);
}

// 文件监视（watch.bsl）的句柄：Windows 是目录（overlapped：事件版接完成端口），Linux 是 inotify 的 fd
pub fn watch_open_path(path: []const u8, overlapped: bool) FsError!i64 {
    return os_watch_open_path(path, overlapped);
}

// Linux：给 inotify 加一个目录的监视（新建、删除、改名、修改、目录自己被删），返回监视号
pub fn watch_add_path(fd: i64, path: []const u8) FsError!i32 {
    return os_watch_add_path(fd, path);
}

// 阻塞地读一批原始的变化；0：系统的缓冲满了（Windows）
pub fn watch_read_sync(h: i64, buf: []u8, recursive: bool) FsError!usize {
    return os_watch_read_sync(h, buf, recursive);
}

// Windows 要收的变化：文件名、目录名、大小、最后写的时间、新建
pub const watch_filter: u32 = 0x1 | 0x2 | 0x8 | 0x10 | 0x40;

pub fn read_dir_path(a: mem.Allocator, path: []const u8) FsError![]DirEntry {
    return os_read_dir_path(a, path);
}

// ---------------------------------------------------------------- 错误

// C 的 errno（POSIX 那份的系统调用失败以后读；Windows 上不调）
pub fn errno() i32 {
    return posix.errno();
}
