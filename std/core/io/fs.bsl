//*
Io 接口（std.md 第 3.3 节）和阻塞版的实现：文件、计时、并发的两个原语（spawn 起一个并发单元、futex 等 / 叫醒，
io.Group 这些搭在它们上面）。等 IO 的代码显式收一个 Io，同一段代码跑在阻塞版和事件版（evented.bsl）上。

    const fs = io.blocking();
    const text = try io.read_file(fs, a, "config.jsonc");
    defer mem.free(a, text);
    try io.write_atomic(fs, a, "out.txt", data);     // 同目录写临时文件再换掉：别人读不到写了一半的

路径一律 UTF-8；Windows 上转成 UTF-16，绝对路径加 \\?\ 前缀（长路径）。大小、偏移都是 u64；读写被信号打断时内部重试。
还没做（std.md 第 3.3 节）：网络、进程、文件监视、文件锁、计时器、select / 取消 / 超时、事件版；Windows 上不成对的 UTF-16 文件名
（WTF-8）、符号链接的 .no_follow；write_atomic 在 Windows 上用 MoveFileExW（不是 ReplaceFileW）。
*//

import builtin;
import std.core.mem;
import std.core.math.time;
import std.core.concurrent.sync;
import std.core.concurrent.thread;
import std.core.concurrent.co;
import std.core.collections;
import std.core.posix;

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
    if (builtin.os == .windows) {
        const h = #ptr_from_int(*anyopaque, f.handle as usize);
        var ov: Overlapped = #zero(Overlapped);
        const flags: u32 = (if (kind == .exclusive) 2 else 0) | (if (wait) 0 else 1); // LOCKFILE_EXCLUSIVE_LOCK / LOCKFILE_FAIL_IMMEDIATELY
        if (LockFileEx(h, flags, 0, 0xFFFFFFFF, 0xFFFFFFFF, &ov) != 0) return true;
        if (GetLastError() != 997) return false; // ERROR_IO_PENDING：事件版打开的文件是 overlapped 的，等它做完
        var n: u32 = 0;
        return GetOverlappedResult(h, &ov, &n, 1) != 0;
    } else {
        const op: i32 = (if (kind == .exclusive) 2 else 1) | (if (wait) 0 else 4); // LOCK_EX / LOCK_SH | LOCK_NB
        while (true) {
            if (flock(f.handle as i32, op) == 0) return true;
            if (errno() != 4) return false; // EINTR 再来
        }
    }
}

extern fn LockFileEx(h: ?*anyopaque, flags: u32, reserved: u32, low: u32, high: u32, ov: *Overlapped) i32;
extern fn UnlockFileEx(h: ?*anyopaque, reserved: u32, low: u32, high: u32, ov: *Overlapped) i32;
extern fn GetOverlappedResult(h: ?*anyopaque, ov: *Overlapped, n: *u32, wait: i32) i32;
extern fn flock(fd: i32, op: i32) i32;

// 打开的文件：Windows 的 HANDLE、Linux 的 fd
pub const File = struct {
    handle: i64,

    pub fn read(self: File, io: Io, buf: []u8) FsError!usize {
        return io.read(self, buf);
    }

    pub fn write_all(self: File, io: Io, data: []const u8) FsError!void {
        var done: usize = 0;
        while (done < data.len) done += try io.write(self, data[done..]);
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
        while (done < data.len) done += try await self.write_op(io, data[done..]);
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
        if (builtin.os == .windows) {
            var ov: Overlapped = #zero(Overlapped);
            _ = UnlockFileEx(#ptr_from_int(*anyopaque, f.handle as usize), 0, 0xFFFFFFFF, 0xFFFFFFFF, &ov);
        } else {
            _ = flock(f.handle as i32, 8); // LOCK_UN
        }
    }

    // 建目录，连上面缺的几层；已经有了不算错（同 mkdir -p、Zig 的 makePath）
    pub fn make_path(self: *Self, path: []const u8) FsError!void {
        for (0 .. path.len + 1) |i| {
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
        defer free_dir(a, entries);
        for (entries) |e| {
            const sep = if (path.ends_with("/") or path.ends_with("\\")) "" else "/";
            const child = try mem.alloc(a, u8, path.len + sep.len + e.name.len);
            defer mem.free(a, child);
            mem.copy(child, path);
            mem.copy(child[path.len..], sep);
            mem.copy(child[path.len + sep.len ..], e.name);
            if (e.is_dir) try self.delete_tree(a, child) else try self.delete(child);
        }
        self.delete(path) catch |e| {
            if (e != error.not_found) return e;
        };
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
            return TcpStream{ .sock = try r.sock };
        } else if (R == NetError!LocalStream) {
            return LocalStream{ .sock = try r.sock };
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

// 整个文件读进来（从 a 分配）
pub fn read_file(io: Io, a: mem.Allocator, path: []const u8) FsError![]u8 {
    const f = try io.open(path, .{});
    defer io.close(f);
    var out: collections.List(u8) = .{};
    errdefer out.deinit(a);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try io.read(f, &buf);
        if (n == 0) break;
        out.append_slice(a, buf[0..n]) catch return error.out_of_memory;
    }
    return out.to_owned_slice(a) catch return error.out_of_memory;
}

// 按大小和修改时间认的文件内容缓存（常驻的服务反复读同一批文件：没变的不再开文件——Windows 上开文件会让杀毒软件扫一遍）：
// read 先 stat，大小和修改时间都没变就给上次读的，变了重读。给出去的内容归缓存：调用方别放、别改；文件变了时旧的那份
// 留到 sweep 才放（调用方在没人再引用旧内容的时候调，比如一次请求做完）。不加锁：同时只给一个线程用
pub const FileCache = struct {
    a: mem.Allocator,
    files: collections.HashMap([]const u8, Entry) = .{},
    retired: collections.List([]u8) = .{},

    const Entry = struct { size: u64, modified_ns: i64, text: []u8 };

    pub fn init(a: mem.Allocator) FileCache {
        return .{ .a };
    }

    pub fn deinit(self: *FileCache) void {
        var it = self.files.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.key);
            mem.free(self.a, e.value.text);
        }
        self.files.deinit(self.a);
        self.sweep();
        self.retired.deinit(self.a);
    }

    pub fn read(self: *FileCache, io: Io, path: []const u8) FsError![]const u8 {
        const st = try io.stat(path);
        const old = self.files.get_ptr(path);
        if (old) |e| {
            if (e.size == st.size and e.modified_ns == st.modified_ns) return e.text;
        }
        const text = try read_file(io, self.a, path);
        if (old) |e| {
            self.retired.push(self.a, e.text) catch return error.out_of_memory;
            e.* = .{ .size = st.size, .modified_ns = st.modified_ns, .text };
        } else {
            const key = mem.dupe(self.a, u8, path) catch return error.out_of_memory;
            self.files.put(self.a, key, .{ .size = st.size, .modified_ns = st.modified_ns, .text }) catch return error.out_of_memory;
        }
        return text;
    }

    // 放掉文件变了以后换下来的旧内容
    pub fn sweep(self: *FileCache) void {
        for (self.retired.items) |t| mem.free(self.a, t);
        self.retired.clear();
    }
};

// 写整个文件（没有就建、有就清空）
pub fn write_file(io: Io, path: []const u8, data: []const u8) FsError!void {
    const f = try io.open(path, .{ .read = false, .write = true, .create = true, .truncate = true });
    defer io.close(f);
    try f.write_all(io, data);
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
    errdefer {
        for (out.items) |p| mem.free(a, p);
        out.deinit(a);
    }
    try walk_into(io, a, root, "", skip, &out);
    out.items.sort();
    return out.to_owned_slice(a) catch return error.out_of_memory;
}

pub fn free_walk(a: mem.Allocator, paths: [][]u8) void {
    for (paths) |p| mem.free(a, p);
    mem.free(a, paths);
}

fn walk_into(io: Io, a: mem.Allocator, root: []const u8, rel: []const u8, skip: ?*fn (WalkEntry) bool, out: *collections.List([]u8)) FsError!void {
    const dir = if (rel.len == 0) try mem.dupe(a, u8, root) else join_rel(a, root, rel) catch return error.out_of_memory;
    defer mem.free(a, dir);
    const entries = io.read_dir(a, dir) catch |e| {
        if (rel.len == 0) return e;
        return;
    };
    defer free_dir(a, entries);
    for (entries) |e| {
        const path = (if (rel.len == 0) mem.dupe(a, u8, e.name) else join_rel(a, rel, e.name)) catch return error.out_of_memory;
        if (skip) |f| {
            if (f(.{ .path, .name = e.name, .is_dir = e.is_dir })) {
                mem.free(a, path);
                continue;
            }
        }
        if (e.is_dir) {
            defer mem.free(a, path);
            try walk_into(io, a, root, path, skip, out);
        } else {
            out.push(a, path) catch {
                mem.free(a, path);
                return error.out_of_memory;
            };
        }
    }
}

fn join_rel(a: mem.Allocator, x: []const u8, y: []const u8) mem.Error![]u8 {
    const out = try mem.alloc(a, u8, x.len + 1 + y.len);
    mem.copy(out, x);
    out[x.len] = '/';
    mem.copy(out[x.len + 1 ..], y);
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
    defer mem.free(a, tmp);
    mem.copy(tmp[0..path.len], path);
    mem.copy(tmp[path.len..], suffix);
    for (0..16) |k| tmp[path.len + suffix.len + k] = "0123456789abcdef"[((unique >> (60 - 4 * (k as u6))) & 0xf) as usize];
    const tmp_path = tmp[0..];
    try write_file(io, tmp_path, data);
    io.rename(tmp_path, path) catch |e| {
        io.delete(tmp_path) catch {};
        return e;
    };
}

// 放掉 read_dir 给的
pub fn free_dir(a: mem.Allocator, entries: []DirEntry) void {
    for (entries) |e| mem.free(a, e.name);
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
        var t = try thread.spawn(mem.gpa(), .{}, call_start, .{ start, ctx });
        t.detach();
        return null;
    }

    // 一个新线程把任务跑完：阻塞版里 await 一个操作就地做完、不挂起，一次恢复就跑到底
    pub fn spawn_task(self: *Blocking, frame: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        _ = self;
        var t = try thread.spawn(mem.gpa(), .{}, run_task, .{ frame, done, ctx });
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
    if (builtin.os == .windows) {
        Sleep(((d.ns + 999999) / 1000000) as u32);
    } else {
        var ts = Timespec{ .sec = (d.ns / 1000000000) as i64, .nsec = (d.ns % 1000000000) as i64 };
        while (nanosleep(&ts, &ts) != 0) {}
    }
}

var blocking_state: Blocking = .{};

// 阻塞版的 Io（读写直接阻塞调用的线程）
pub fn blocking() Io {
    return &blocking_state as Io;
}

// ---------------------------------------------------------------- 两个版本共用的同步实现（事件版在循环外、交给常驻线程时也用）

pub fn close_file(f: File) void {
    if (builtin.os == .windows) {
        _ = CloseHandle(#ptr_from_int(*anyopaque, f.handle as usize));
    } else {
        _ = close(f.handle as i32);
    }
}

pub fn read_sync(f: File, buf: []u8) FsError!usize {
    if (builtin.os == .windows) {
        var got: u32 = 0;
        const n = #min(buf.len, 0x40000000) as u32;
        if (ReadFile(#ptr_from_int(*anyopaque, f.handle as usize), buf.ptr, n, &got, null) == 0) {
            if (GetLastError() == 109) return 0; // ERROR_BROKEN_PIPE：管道的另一头关了，算读完
            return error.read_failed;
        }
        return got as usize;
    } else {
        while (true) {
            const n = read(f.handle as i32, buf.ptr, buf.len);
            if (n >= 0) return n as usize;
            if (errno() != 4) return error.read_failed;
        }
    }
}

pub fn write_sync(f: File, data: []const u8) FsError!usize {
    if (builtin.os == .windows) {
        var put: u32 = 0;
        const n = #min(data.len, 0x40000000) as u32;
        if (WriteFile(#ptr_from_int(*anyopaque, f.handle as usize), data.ptr, n, &put, null) == 0) return win_write_error();
        return put as usize;
    } else {
        while (true) {
            const n = write(f.handle as i32, data.ptr, data.len);
            if (n >= 0) return n as usize;
            const e = errno();
            if (e == 28) return error.no_space;
            if (e != 4) return error.write_failed;
        }
    }
}

pub fn read_at_sync(f: File, buf: []u8, offset: u64) FsError!usize {
    if (builtin.os == .windows) {
        var ov = Overlapped{ .internal = 0, .internal_high = 0, .offset = offset as u32, .offset_high = (offset >> 32) as u32, .event = null };
        var got: u32 = 0;
        const n = #min(buf.len, 0x40000000) as u32;
        if (ReadFile(#ptr_from_int(*anyopaque, f.handle as usize), buf.ptr, n, &got, &ov) == 0) {
            if (GetLastError() == 38) return 0; // ERROR_HANDLE_EOF
            return error.read_failed;
        }
        return got as usize;
    } else {
        while (true) {
            const n = posix.pread(f.handle as i32, buf.ptr, buf.len, offset as i64);
            if (n >= 0) return n as usize;
            if (errno() != 4) return error.read_failed;
        }
    }
}

pub fn write_at_sync(f: File, data: []const u8, offset: u64) FsError!usize {
    if (builtin.os == .windows) {
        var ov = Overlapped{ .internal = 0, .internal_high = 0, .offset = offset as u32, .offset_high = (offset >> 32) as u32, .event = null };
        var put: u32 = 0;
        const n = #min(data.len, 0x40000000) as u32;
        if (WriteFile(#ptr_from_int(*anyopaque, f.handle as usize), data.ptr, n, &put, &ov) == 0) return win_write_error();
        return put as usize;
    } else {
        while (true) {
            const n = posix.pwrite(f.handle as i32, data.ptr, data.len, offset as i64);
            if (n >= 0) return n as usize;
            const e = errno();
            if (e == 28) return error.no_space;
            if (e != 4) return error.write_failed;
        }
    }
}

// 打开：overlapped 是 Windows 的 FILE_FLAG_OVERLAPPED（事件版接 IOCP；这样的句柄没有文件位置，读写都要给偏移）
pub fn open_file(path: []const u8, opts: OpenOptions, overlapped: bool) FsError!File {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        var access: u32 = 0;
        if (opts.read) access |= 0x80000000; // GENERIC_READ
        if (opts.append) access |= 0x0004 else if (opts.write) access |= 0x40000000; // FILE_APPEND_DATA / GENERIC_WRITE
        var disposition: u32 = 3; // OPEN_EXISTING
        if (opts.create and opts.exclusive) {
            disposition = 1; // CREATE_NEW
        } else if (opts.create and opts.truncate) {
            disposition = 2; // CREATE_ALWAYS
        } else if (opts.create) {
            disposition = 4; // OPEN_ALWAYS
        } else if (opts.truncate) {
            disposition = 5; // TRUNCATE_EXISTING
        }
        var flags: u32 = 0x80 | 0x02000000; // NORMAL | BACKUP_SEMANTICS（目录也能开）
        if (overlapped) flags |= 0x40000000; // FILE_FLAG_OVERLAPPED
        const h = CreateFileW(w, access, 7, null, disposition, flags, null) orelse return win_error(); // 共享读写删
        if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error(); // INVALID_HANDLE_VALUE
        return File{ .handle = #int_from_ptr(h) as i64 };
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        var flags: i32 = posix.o_cloexec;
        if (opts.read and (opts.write or opts.append)) flags |= 2 else if (opts.write or opts.append) flags |= 1; // O_RDWR / O_WRONLY（两边一样）
        if (opts.create) flags |= posix.o_creat;
        if (opts.exclusive) flags |= posix.o_excl;
        if (opts.truncate) flags |= posix.o_trunc;
        if (opts.append) flags |= posix.o_append;
        while (true) {
            const fd = open(p, flags, 0o666 as u32);
            if (fd >= 0) return File{ .handle = fd as i64 };
            const e = errno();
            if (e != 4) return posix_error(e); // EINTR：重试
        }
    }
}

pub fn stat_path(path: []const u8) FsError!Stat {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        var d: FileAttributeData = undefined;
        if (GetFileAttributesExW(w, 0, &d) == 0) return win_error();
        const ft = ((d.write_high as u64) << 32) | (d.write_low as u64); // 1601 年起的 100 纳秒
        return Stat{ .size = ((d.size_high as u64) << 32) | (d.size_low as u64), .is_dir = d.attributes & 0x10 != 0, .modified_ns = ((ft as i64) - 116444736000000000) * 100 };
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        var st: StatBuf = undefined;
        if (fstatat(posix.at_fdcwd, p, &st, 0) != 0) return posix_error(errno());
        return Stat{ .size = st.size as u64, .is_dir = st.mode & 0o170000 == 0o040000, .modified_ns = st.mtime_sec * 1000000000 + st.mtime_nsec };
    }
}

pub fn touch_path(path: []const u8) FsError!void {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        // FILE_WRITE_ATTRIBUTES，共享读写删，OPEN_EXISTING，FILE_FLAG_BACKUP_SEMANTICS（目录也行）
        const h = CreateFileW(w, 0x100, 7, null, 3, 0x02000000, null) orelse return win_error();
        if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
        defer _ = CloseHandle(h);
        var now: u64 = 0;
        GetSystemTimeAsFileTime(&now);
        if (SetFileTime(h, null, null, &now) == 0) return win_error();
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        if (utimensat(posix.at_fdcwd, p, null, 0) != 0) return posix_error(errno()); // 时间给空是现在
    }
}

pub fn delete_path(path: []const u8) FsError!void {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        if (DeleteFileW(w) != 0) return;
        const e = GetLastError();
        if (e != 5) return win_error_code(e);
        if (RemoveDirectoryW(w) != 0) return; // 目录：DeleteFileW 给 ACCESS_DENIED
        const d = GetLastError();
        return win_error_code(if (d == 267) e else d); // 不是目录（真的没权限）报原来的；目录不空报 not_empty
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        if (unlink(p) == 0) return;
        const e = errno();
        // 是目录：Linux 给 EISDIR，macOS 给 EPERM（POSIX 允许）——EPERM 时试一下 rmdir，不是目录（真的没权限）报原来的
        if (e != posix.eisdir and e != posix.eperm) return posix_error(e);
        if (rmdir(p) == 0) return;
        const d = errno();
        return posix_error(if (e == posix.eperm and d == posix.enotdir) e else d); // 目录不空报 not_empty
    }
}

pub fn rename_path(from: []const u8, to: []const u8) FsError!void {
    if (builtin.os == .windows) {
        var wf: WidePath = undefined;
        var wt: WidePath = undefined;
        const a = try wide_path(from, &wf);
        const b = try wide_path(to, &wt);
        if (MoveFileExW(a, b, 1 | 8) == 0) return win_error(); // REPLACE_EXISTING | WRITE_THROUGH
    } else {
        var zf: ZPath = undefined;
        var zt: ZPath = undefined;
        const a = try z_path(from, &zf);
        const b = try z_path(to, &zt);
        if (rename(a, b) != 0) return posix_error(errno());
    }
}

pub fn make_dir_path(path: []const u8) FsError!void {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        if (CreateDirectoryW(w, null) == 0) return win_error();
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        if (mkdir(p, 0o777) != 0) return posix_error(errno());
    }
}

// 文件监视（watch.bsl）的句柄：Windows 是目录（overlapped：事件版接完成端口），Linux 是 inotify 的 fd
pub fn watch_open_path(path: []const u8, overlapped: bool) FsError!i64 {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        var flags: u32 = 0x02000000; // FILE_FLAG_BACKUP_SEMANTICS：打开目录
        if (overlapped) flags |= 0x40000000;
        const h = CreateFileW(w, 1, 7, null, 3, flags, null) orelse return win_error(); // FILE_LIST_DIRECTORY，共享读写删，OPEN_EXISTING
        if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
        return #int_from_ptr(h) as i64;
    } else if (posix.darwin) {
        return error.unsupported; // macOS 的文件监视（kqueue / FSEvents）还没做
    } else {
        const fd = inotify_init1(0x80000); // IN_CLOEXEC
        if (fd < 0) return posix_error(errno());
        return fd as i64;
    }
}

// Linux：给 inotify 加一个目录的监视（新建、删除、改名、修改、目录自己被删），返回监视号
pub fn watch_add_path(fd: i64, path: []const u8) FsError!i32 {
    if (builtin.os == .windows) {
        return error.invalid_path;
    } else if (posix.darwin) {
        return error.unsupported;
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        const wd = inotify_add_watch(fd as i32, p, 0x2 | 0x40 | 0x80 | 0x100 | 0x200 | 0x400 | 0x01000000); // … | IN_ONLYDIR
        if (wd < 0) return posix_error(errno());
        return wd;
    }
}

// 阻塞地读一批原始的变化；0：系统的缓冲满了（Windows）
pub fn watch_read_sync(h: i64, buf: []u8, recursive: bool) FsError!usize {
    if (builtin.os == .windows) {
        var got: u32 = 0;
        if (ReadDirectoryChangesW(#ptr_from_int(*anyopaque, h as usize), buf.ptr, #min(buf.len, 0x10000) as u32, if (recursive) 1 else 0, watch_filter, &got, null, null) == 0) return win_error();
        return got as usize;
    } else {
        while (true) {
            const n = read(h as i32, buf.ptr, buf.len);
            if (n >= 0) return n as usize;
            if (errno() != 4) return error.read_failed;
        }
    }
}

// Windows 要收的变化：文件名、目录名、大小、最后写的时间、新建
pub const watch_filter: u32 = 0x1 | 0x2 | 0x8 | 0x10 | 0x40;

pub fn read_dir_path(a: mem.Allocator, path: []const u8) FsError![]DirEntry {
    var out: collections.List(DirEntry) = .{};
    errdefer {
        for (out.items) |e| mem.free(a, e.name);
        out.deinit(a);
    }
    if (builtin.os == .windows) {
        var pat: [4096]u8 = undefined; // path\*
        if (path.len + 2 > pat.len) return error.invalid_path;
        mem.copy(pat[0..path.len], path);
        pat[path.len] = '\\';
        pat[path.len + 1] = '*';
        var wide: WidePath = undefined;
        const w = try wide_path(pat[0 .. path.len + 2], &wide);
        var fd: FindData = undefined;
        const h = FindFirstFileW(w, &fd) orelse return win_error();
        if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
        defer _ = FindClose(h);
        while (true) {
            var name: [1040]u8 = undefined;
            const n = WideCharToMultiByte(65001, 0, &fd.name, -1, &name, 1040, null, null);
            if (n > 1) {
                const s = name[0 .. (n - 1) as usize];
                if (s != "." and s != "..") {
                    const copy = mem.dupe(a, u8, s) catch return error.out_of_memory;
                    out.push(a, .{ .name = copy, .is_dir = fd.attributes & 0x10 != 0 }) catch {
                        mem.free(a, copy);
                        return error.out_of_memory;
                    };
                }
            }
            if (FindNextFileW(h, &fd) == 0) break;
        }
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        const d = opendir(p) orelse return posix_error(errno());
        defer _ = closedir(d);
        while (readdir(d)) |e| {
            var n: usize = 0;
            while (e.name[n] != 0) n += 1;
            const s = e.name[0..n];
            if (s == "." or s == "..") continue;
            const copy = mem.dupe(a, u8, s) catch return error.out_of_memory;
            out.push(a, .{ .name = copy, .is_dir = e.kind == 4 }) catch { // DT_DIR
                mem.free(a, copy);
                return error.out_of_memory;
            };
        }
    }
    return out.to_owned_slice(a) catch return error.out_of_memory;
}

// ---------------------------------------------------------------- 路径和错误

const WidePath = [4096]u16;
const ZPath = [4096]u8;

// UTF-8 → 以 0 结尾的 UTF-16（Windows）；绝对路径（C:\…）加 \\?\，斜杠换成反斜杠、去掉 . 和 .. 这样的段
// （\\?\ 下 Windows 不再规范化路径：不认 /，. 和 .. 当成名字；同 Rust 的 GetFullPathNameW、Zig 的 wToPrefixedFileW）
fn wide_path(path: []const u8, buf: *WidePath) FsError![*]const u16 {
    var start: usize = 0;
    const absolute = (path.len >= 3 and path[1] == ':' and (path[2] == '\\' or path[2] == '/'));
    if (absolute) {
        buf[0] = '\\';
        buf[1] = '\\';
        buf[2] = '?';
        buf[3] = '\\';
        start = 4;
    }
    if (path.len == 0) return error.invalid_path;
    const n = MultiByteToWideChar(65001, 8, path.ptr, path.len as i32, buf[start..].ptr, (buf.len - start - 1) as i32); // MB_ERR_INVALID_CHARS
    if (n <= 0) return error.invalid_path;
    var end = start + (n as usize);
    if (absolute) end = start + drop_dot_segments(buf[start..end]);
    buf[end] = 0;
    return buf[0..].ptr;
}

// p 是 C:… 这样的绝对路径（UTF-16）：分隔符都换成 \、连着的并成一个，去掉 . 段，.. 退掉前一段（退不过盘符），原地改；新长度
fn drop_dot_segments(p: []u16) usize {
    var w: usize = 2; // 盘符 C: 留着
    var i: usize = 2;
    while (i < p.len) {
        while (i < p.len and (p[i] == '\\' or p[i] == '/')) i += 1;
        const s = i;
        while (i < p.len and p[i] != '\\' and p[i] != '/') i += 1;
        const len = i - s;
        if (len == 0 or (len == 1 and p[s] == '.')) continue;
        if (len == 2 and p[s] == '.' and p[s + 1] == '.') {
            while (w > 2 and p[w - 1] != '\\') w -= 1;
            if (w > 2) w -= 1;
            continue;
        }
        p[w] = '\\';
        w += 1;
        for (s..i) |k| { // w 不超过 s：往前挪不会盖掉还没读的
            p[w] = p[k];
            w += 1;
        }
    }
    if (w == 2) { // 只剩盘符：C:\
        p[2] = '\\';
        w = 3;
    }
    return w;
}

// 以 0 结尾的副本（Linux 的系统调用要）
fn z_path(path: []const u8, buf: *ZPath) FsError![*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return error.invalid_path;
    mem.copy(buf[0..path.len], path);
    buf[path.len] = 0;
    for (path) |c| if (c == 0) return error.invalid_path;
    return buf[0..].ptr as [*:0]const u8;
}

fn win_error() FsError {
    return win_error_code(GetLastError());
}

fn win_error_code(e: u32) FsError {
    if (e == 2 or e == 3) return error.not_found; // FILE_NOT_FOUND / PATH_NOT_FOUND
    if (e == 5 or e == 32) return error.access_denied; // ACCESS_DENIED / SHARING_VIOLATION
    if (e == 80 or e == 183) return error.already_exists; // FILE_EXISTS / ALREADY_EXISTS
    if (e == 112) return error.no_space; // DISK_FULL
    if (e == 123 or e == 161) return error.invalid_path; // INVALID_NAME / BAD_PATHNAME
    if (e == 267) return error.not_dir; // DIRECTORY
    if (e == 145) return error.not_empty; // DIR_NOT_EMPTY
    return error.read_failed;
}

fn win_write_error() FsError {
    const e = GetLastError();
    if (e == 112) return error.no_space;
    return error.write_failed;
}

pub fn errno() i32 {
    if (builtin.os == .windows) {
        return 0; // 只在 POSIX 的分支里用
    } else {
        return posix.errno();
    }
}

fn posix_error(e: i32) FsError {
    if (e == posix.enoent) return error.not_found;
    if (e == posix.eperm or e == posix.eacces) return error.access_denied;
    if (e == posix.enotempty) return error.not_empty;
    if (e == posix.eexist) return error.already_exists;
    if (e == posix.eisdir) return error.is_dir;
    if (e == posix.enotdir) return error.not_dir;
    if (e == posix.enospc) return error.no_space;
    if (e == posix.enametoolong or e == posix.einval) return error.invalid_path;
    return error.read_failed;
}

// Windows
const Overlapped = struct { internal: u64, internal_high: u64, offset: u32, offset_high: u32, event: ?*anyopaque };
const FileAttributeData = struct {
    attributes: u32,
    create_low: u32,
    create_high: u32,
    access_low: u32,
    access_high: u32,
    write_low: u32,
    write_high: u32,
    size_high: u32,
    size_low: u32,
};
const FindData = struct { // WIN32_FIND_DATAW
    attributes: u32,
    create_low: u32,
    create_high: u32,
    access_low: u32,
    access_high: u32,
    write_low: u32,
    write_high: u32,
    size_high: u32,
    size_low: u32,
    reserved0: u32,
    reserved1: u32,
    name: [260]u16,
    alt_name: [14]u16,
};
extern fn CreateFileW(name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) ?*anyopaque;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetSystemTimeAsFileTime(out: *u64) void;
extern fn SetFileTime(h: ?*anyopaque, created: ?*const u64, accessed: ?*const u64, written: ?*const u64) i32;
extern fn ReadFile(h: ?*anyopaque, buf: [*]u8, n: u32, got: *u32, ov: ?*Overlapped) i32;
extern fn WriteFile(h: ?*anyopaque, data: [*]const u8, n: u32, put: *u32, ov: ?*Overlapped) i32;
extern fn GetLastError() u32;
extern fn GetFileAttributesExW(name: [*]const u16, level: i32, out: *FileAttributeData) i32;
extern fn DeleteFileW(name: [*]const u16) i32;
extern fn RemoveDirectoryW(name: [*]const u16) i32;
extern fn MoveFileExW(from: [*]const u16, to: [*]const u16, flags: u32) i32;
extern fn CreateDirectoryW(name: [*]const u16, sa: ?*anyopaque) i32;
extern fn FindFirstFileW(pattern: [*]const u16, out: *FindData) ?*anyopaque;
extern fn FindNextFileW(h: ?*anyopaque, out: *FindData) i32;
extern fn FindClose(h: ?*anyopaque) i32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
extern fn WideCharToMultiByte(cp: u32, flags: u32, src: [*]const u16, n: i32, dst: [*]u8, cap: i32, def: ?*anyopaque, used: ?*i32) i32;
extern fn Sleep(ms: u32) void;
extern fn ReadDirectoryChangesW(h: ?*anyopaque, buf: [*]u8, len: u32, subtree: i32, filter: u32, got: *u32, ov: ?*Overlapped, routine: ?*anyopaque) i32;

// Linux（glibc）
const Timespec = struct { sec: i64, nsec: i64 };
// struct stat：x86_64 有自己的布局（nlink 在 mode 前面、144 字节）；aarch64 这些新架构用内核通用的（asm-generic/stat.h，128 字节）
const StatBuf = if (posix.darwin) StatDarwin else if (builtin.arch == "x86_64") StatX86 else StatGeneric;
// macOS 的 struct stat（64 位的 inode，arm64 上只有这一种，144 字节）：时间在大小前面，还有建立时间
const StatDarwin = struct {
    dev: i32,
    mode: u16,
    nlink: u16,
    ino: u64,
    uid: u32,
    gid: u32,
    rdev: i32,
    pad0: i32,
    atime_sec: i64,
    atime_nsec: i64,
    mtime_sec: i64,
    mtime_nsec: i64,
    ctime_sec: i64,
    ctime_nsec: i64,
    birthtime_sec: i64,
    birthtime_nsec: i64,
    size: i64,
    blocks: i64,
    blksize: i32,
    flags: u32,
    gen: u32,
    lspare: i32,
    qspare: [2]i64,
};
const StatGeneric = struct {
    dev: u64,
    ino: u64,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    rdev: u64,
    pad1: u64,
    size: i64,
    blksize: i32,
    pad2: i32,
    blocks: i64,
    atime_sec: i64,
    atime_nsec: i64,
    mtime_sec: i64,
    mtime_nsec: i64,
    ctime_sec: i64,
    ctime_nsec: i64,
    reserved: [2]u32,
};
const StatX86 = struct {
    dev: u64,
    ino: u64,
    nlink: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    pad0: u32,
    rdev: u64,
    size: i64,
    blksize: i64,
    blocks: i64,
    atime_sec: i64,
    atime_nsec: i64,
    mtime_sec: i64,
    mtime_nsec: i64,
    ctime_sec: i64,
    ctime_nsec: i64,
    reserved: [3]i64,
};
const Dirent = if (posix.darwin) DirentDarwin else DirentLinux;
const DirentLinux = struct { ino: u64, off: i64, reclen: u16, kind: u8, name: [256]u8 }; // struct dirent（= dirent64）
const DirentDarwin = struct { ino: u64, seekoff: u64, reclen: u16, namlen: u16, kind: u8, name: [1024]u8 }; // macOS 的（64 位的 inode）
const Dir = struct {};
extern fn open(path: [*:0]const u8, flags: i32, ...) i32;
extern fn close(fd: i32) i32;
extern fn read(fd: i32, buf: [*]u8, n: usize) isize;
extern fn write(fd: i32, data: [*]const u8, n: usize) isize;
extern fn fstatat(dirfd: i32, path: [*:0]const u8, out: *StatBuf, flags: i32) i32;
extern fn unlink(path: [*:0]const u8) i32;
extern fn utimensat(dirfd: i32, path: [*:0]const u8, times: ?*const anyopaque, flags: i32) i32;
extern fn rmdir(path: [*:0]const u8) i32;
extern fn rename(from: [*:0]const u8, to: [*:0]const u8) i32;
extern fn mkdir(path: [*:0]const u8, mode: u32) i32;
extern fn opendir(path: [*:0]const u8) ?*Dir;
extern fn readdir(d: *Dir) ?*Dirent;
extern fn closedir(d: *Dir) i32;
extern fn nanosleep(req: *const Timespec, rem: ?*Timespec) i32;
extern fn inotify_init1(flags: i32) i32;
extern fn inotify_add_watch(fd: i32, path: [*:0]const u8, mask: u32) i32;
