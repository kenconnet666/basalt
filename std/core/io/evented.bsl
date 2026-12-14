//*
事件版 Io（std.md 第 3.3 节，自己写，参考 libuv、Zig 0.17 的 std.Io、zio）：一个线程上的事件循环，跑有栈协程（std.core.co.Fiber）
和无栈任务（async fn 的帧）。

    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    ev.run(serve, .{ ev.io(), a });               // serve 跑在一个协程里；它和它起的协程、任务等 IO 时让出给循环

做法：要等的操作都经 submit（fs.bsl 的 Op）。start 开始它（交给系统、挂上计时器、记进 futex 的等待表、交给常驻线程），
等的时候让出——有栈协程停在 co.park 上，无栈任务的帧挂起（await 的 await_suspend 返回 true）；完成时在循环的线程上由 finish
把系统给的结果翻成 op.res，再把等它的放回就绪队列。同一个时刻只有一个在跑，不用锁。事件版私用的那块（EvOp：OVERLAPPED、
叫醒谁、地址的缓冲）在 Op.sys 里，Op 在协程的栈上或者任务的帧里，等完才离开。
后端：Windows 是 IOCP——文件按 FILE_FLAG_OVERLAPPED 打开、接到完成端口上，这样的句柄没有文件位置，顺序读写的位置记在循环里；
Linux 是 io_uring——读写提交 IORING_OP_READ / WRITE（顺序读写给偏移 -1 用文件自己的位置），等待带超时用 IORING_ENTER_EXT_ARG
（5.11 以后的内核），起不来（老内核、容器里禁了、qemu-user）时要等的操作都交给常驻线程（就地做会卡住循环：inotify、管道、套接字可能一直等），
叫醒照旧经 eventfd、循环在它上面 poll。没有异步接口的（stat 这些和 run_blocking 经 call、
Windows 上本地套接字的连接、不支持 AcceptEx 时的本地 accept）交给几个常驻线程（第一次用时起、都忙着时再加，最多 4 个），
做完从那个线程叫醒循环（Windows 投完成包、Linux 写一个挂在 io_uring 里的 eventfd）。
无栈任务（spawn_task：io.Group / io.future 收 async fn 时用）：一个任务单元记着根帧、取消的标记、正在等的操作；循环恢复它停着的
那个帧，根帧做完时调交来的 done。任务里用同步的写法等（io.read 这些）会卡住整个循环：panic，要 await 能 await 的写法。
边界：run 在 f 返回时返回，还挂着的协程、任务不管（用 Group 等它们做完）；还有没做完的时 deinit 是错（panic）；
所有的都在等、又没有计时器和在飞的 IO 时是死锁（panic）；不在这个循环里调要等的操作时退回阻塞的做法；
循环打开的文件（Windows 上）只能在它的协程、任务里读写；协程的栈默认 256 KB（read_file 在栈上放 64 KB 的缓冲），Windows 上一次提交全部。
还没做：Windows 的计时器是毫秒级的；Windows 的栈按需提交。
*//

import builtin;
import std.core.mem;
import std.core.math.time;
import std.core.concurrent.co;
import std.core.concurrent.sync;
import std.core.concurrent.thread;
import std.core.collections.{Deque, PriorityQueue, List, HashMap};
import std.core.posix;

pub const InitError = error{ system_resources, out_of_memory };

const Timer = struct { deadline: u64, seq: u64, op: *EvOp };

fn timer_less(a: *const Timer, b: *const Timer) bool {
    if (a.deadline != b.deadline) return a.deadline < b.deadline;
    return a.seq < b.seq;
}

const Waiter = struct { addr: *const u32, op: *EvOp };

// 在等的时候怎么撤（取消时照它）：futex、uncancelable（等子进程、等另一个线程）不响应取消
const WaitKind = enum(u8) { timer, futex, os, uncancelable };

// 就绪队列里的一项：一个有栈协程，或者一个无栈任务停着的帧（和它的任务单元）
const Ready = struct { fiber: ?*co.Fiber, frame: ?*anyopaque, task: ?*TaskUnit };

//*
交给循环跑的一个无栈任务：根帧、取消的标记、正在等的操作（取消时照它撤）；根帧做完时调 done(ctx)。
结构化的取消：在一个任务里起的任务挂在它下面（parent / 子任务的链表），取消它时连子任务一起取消；子任务做完时摘下来，
父任务先做完的话子任务成了没有父任务的
*//
const TaskUnit = struct {
    root: *anyopaque,
    canceled: bool,
    wait: ?*EvOp,
    done: *fn (?*anyopaque) void,
    ctx: ?*anyopaque,
    parent: ?*TaskUnit,
    first_child: ?*TaskUnit,
    prev: ?*TaskUnit, // 同一个父任务的子任务链表
    next: ?*TaskUnit,
};

// 任务做完：从父任务的子任务链表里摘下来；它自己的子任务成了没有父任务的
fn unlink_task(t: *TaskUnit) void {
    if (t.parent) |p| {
        if (t.prev) |a| {
            a.next = t.next;
        } else {
            p.first_child = t.next;
        }
        if (t.next) |b| b.prev = t.prev;
    }
    var c = t.first_child;
    while (c) |x| {
        x.parent = null;
        c = x.next;
    }
}

// 取消用的句柄：有栈协程是 Fiber 的地址，任务单元是它的地址加 1（都至少按 8 对齐）
fn task_of(unit: *anyopaque) ?*TaskUnit {
    const at = #int_from_ptr(unit);
    if (at & 1 == 0) return null;
    return #ptr_from_int(*TaskUnit, at - 1);
}

//*
事件版放在 Op.sys 里的一块。OVERLAPPED 在最前面：完成包里的 OVERLAPPED 指针就是它；Linux 的 user_data 是它的地址
（至少按 8 对齐；1 留给 eventfd 的 READ、0 留给取消请求）
*//
const EvOp = struct {
    ov: WinOverlapped,
    op: *Op, // 它所在的 Op
    fiber: ?*co.Fiber, // 谁在等：有栈协程，或者无栈任务停着的帧和它的任务单元
    frame: ?*anyopaque,
    task: ?*TaskUnit,
    kind: WaitKind,
    pooled: bool, // 交给了常驻线程：做完时结果已经在 op.res 里
    v6: bool, // Windows 的 accept：监听的套接字是不是 IPv6
    status: u32, // Windows：完成包的状态、字节数
    bytes: u32,
    res: i32, // Linux：CQE 的 res
    seq: u64, // 计时器的序号
    handle: usize, // 取消用：Windows 发起操作的句柄
    aux: usize, // 各操作自己的：accept / connect 新建的套接字、pidfd、线程池的等待句柄
    port: ?*anyopaque, // Windows：等子进程时线程池的回调往这投完成包
    ev: ?*Evented, // 交给常驻线程的：做完时叫醒哪个循环
    scratch: [32]u64, // AcceptEx 的两个地址、connect 的地址、UDP 的 msghdr / iovec / 对方地址、WsaBuf 和 flags
};

fn ev_op(op: *Op) *EvOp {
    if (#size_of(EvOp) > #size_of(OpSys)) #compile_error("io.Evented: EvOp doesn't fit in Op.sys");
    return &op.sys as *EvOp;
}

// 各操作放在 EvOp.scratch 里的
const SockScratch = struct { wb: WsaBuf, flags: u32 }; // WSARecv / WSASend
const UdpScratch = struct { wb: WsaBuf, flags: u32, from_len: i32, from: [28]u8, sa: SockAddr, iov: Iovec, msg: MsgHdr };

// 取消时的结果要不要给：futex、call、等子进程不响应取消
fn cancelable(req: Req) bool {
    return switch (req) {
        .futex_wait, .call, .process_wait => false,
        else => true,
    };
}

// Windows：循环打开的文件（overlapped）的顺序读写位置
const FilePos = struct { pos: u64, append: bool };

// 正在跑的循环（run 里设）：它的方法只在它自己的协程、任务里让出
threadlocal var current_loop: ?*Evented = null;

// 当前线程上的 Io：在一个事件版循环的 run 里（它的协程、任务里）是那个循环，别处是阻塞版（给 C 的钩子 bs_io_current）
pub fn current() Io {
    if (current_loop) |ev| return ev.io();
    if (running_sim()) |s| return s.io(); // io.SimIo 的 run 里
    return blocking();
}

pub const Evented = struct {
    a: mem.Allocator,
    stack_size: usize,
    wake_from_threads: bool,
    ready: Deque(Ready),
    timers: PriorityQueue(Timer),
    waiters: List(Waiter),
    files: HashMap(i64, FilePos),
    socks: HashMap(i64, bool), // Windows：循环建的、接到完成端口上的套接字（值是不是 IPv6）
    dead_timers: HashMap(u64, bool), // 被取消了的计时器（按序号；到期弹出来时丢掉）
    accept_ex: usize, // Windows：AcceptEx / ConnectEx 的地址（第一次用时经 WSAIoctl 拿）
    connect_ex: usize,
    live: usize, // spawn / spawn_task 起的还没做完的
    in_flight: usize, // 等着系统或者常驻线程做完的操作
    seq: u64,
    cur_task: ?*TaskUnit, // 正在跑的任务（循环恢复它的帧时设）
    port: ?*anyopaque, // Windows：完成端口
    ring: Uring, // Linux：io_uring（fd < 0：没有，直接做）
    // Linux：别的线程叫醒循环——记进 remote（带锁）、写 eventfd；循环里一直挂着一个对它的 READ（第一次用时挂上）
    wake_fd: i32, // 叫醒循环的：Linux 是 eventfd（读写同一个）、macOS 是管道的读端（poll 它）
    wake_wr: i32, // 写这头叫醒：Linux 同 wake_fd、macOS 是管道的写端
    wake_buf: u64,
    wake_armed: bool,
    remote_lock: sync.Mutex,
    remote: List(*EvOp), // Linux：常驻线程做完的
    remote_wakes: List(RemoteWake), // Linux：别的线程的 futex_wake（循环的线程替它们叫）
    // 常驻线程：从 pool_jobs 里取活（第一次用时起，忙不过来时再加，最多 pool_max 个）
    pool_lock: sync.Mutex,
    pool_jobs: Deque(*EvOp),
    pool_sem: sync.Semaphore,
    pool_threads: List(thread.Thread(void)),
    pool_busy: u32,
    pool_stop: bool,

    pub const Options = struct {
        stack_size: usize = 256 * 1024, // spawn 起的协程的栈
        // 别的线程（不是 run_blocking 交出去的）会 futex_wake 这个循环里等着的时设上：所有的都在等时不当成死锁，等别的线程来叫
        wake_from_threads: bool = false,
    };

    pub fn init(a: mem.Allocator, opts: Options) InitError!Evented {
        var ev = Evented{
            .a,
            .stack_size = opts.stack_size,
            .wake_from_threads = opts.wake_from_threads,
            .ready = .{},
            .timers = PriorityQueue(Timer).init(timer_less),
            .waiters = .{},
            .files = .{},
            .socks = .{},
            .dead_timers = .{},
            .accept_ex = 0,
            .connect_ex = 0,
            .live = 0,
            .in_flight = 0,
            .seq = 0,
            .cur_task = null,
            .port = null,
            .ring = Uring.none(),
            .wake_fd = -1,
            .wake_wr = -1,
            .wake_buf = 0,
            .wake_armed = false,
            .remote_lock = .{},
            .remote = .{},
            .remote_wakes = .{},
            .pool_lock = .{},
            .pool_jobs = .{},
            .pool_sem = .{},
            .pool_threads = .{},
            .pool_busy = 0,
            .pool_stop = false,
        };
        if (builtin.os == .windows) {
            ev.port = CreateIoCompletionPort(#ptr_from_int(*anyopaque, 0xFFFFFFFFFFFFFFFF), null, 0, 1) orelse return error.system_resources;
        } else {
            ev.ring = Uring.init(); // 起不来时是 none：自动走没有 io_uring 的做法
        }
        return ev;
    }

    pub fn deinit(self: *Evented) void {
        if (self.live != 0) #panic("io.Evented.deinit: coroutines or tasks are still running (wait for their group first)");
        self.ready.deinit(self.a);
        self.timers.deinit(self.a);
        self.waiters.deinit(self.a);
        self.files.deinit(self.a);
        self.socks.deinit(self.a);
        self.dead_timers.deinit(self.a);
        self.remote.deinit(self.a);
        self.remote_wakes.deinit(self.a);
        { // 常驻线程：叫它们退出、等它们做完
            var g = self.pool_lock.lock();
            defer g.deinit();
            self.pool_stop = true;
        }
        self.pool_sem.release(self.pool_threads.items.len as u32);
        for (self.pool_threads.items) |*t| t.join();
        self.pool_threads.deinit(self.a);
        self.pool_jobs.deinit(self.a);
        if (builtin.os == .windows) {
            _ = CloseHandle(self.port);
        } else {
            self.ring.deinit(); // 挂着的 eventfd 的 READ 跟着环一起没
            if (self.wake_fd >= 0) _ = close(self.wake_fd);
            if (self.wake_wr >= 0 and self.wake_wr != self.wake_fd) _ = close(self.wake_wr);
        }
    }

    pub fn io(self: *Evented) Io {
        return self as Io;
    }

    // 在一个协程（1 MB 的栈）里跑 f(args…) 到它返回：期间它和它起的协程、任务等 IO 时让出给循环；返回 f 的返回值。
    // f 是 async fn 时当任务跑（主协程起它、等它），返回任务的结果
    pub fn run(self: *Evented, f: $F, args: $A) ResultOf(F) {
        if (comptime co.is_task(#return_type(F))) {
            if (ResultOf(F) == void) {
                self.run(TaskMain(F, A).main, .{ self.io(), self.a, f, args });
            } else {
                return self.run(TaskMain(F, A).main, .{ self.io(), self.a, f, args });
            }
        } else {
            var main = co.spawn(.{ .stack_size = 1024 * 1024 }, f, args) catch #panic("io.Evented.run: out of memory for the main coroutine");
            defer main.deinit();
            const outer = current_loop;
            current_loop = self;
            defer current_loop = outer;
            if (builtin.os != .windows) _ = self.arm_wake(); // 别的线程叫醒循环用的 eventfd 先挂上
            self.push_ready(.{ .fiber = main.fiber.?, .frame = null, .task = null });
            self.loop(main.fiber.?);
            if (#return_type(F) == void) {
                return;
            } else {
                return main.result();
            }
        }
    }

    // 跑就绪的、等系统，直到 main 做完
    fn loop(self: *Evented, main: *co.Fiber) void {
        while (!main.is_done()) {
            while (self.ready.pop_front()) |r| self.run_ready(r, main);
            if (main.is_done()) return;
            var timeout: ?u64 = null;
            if (self.timers.peek()) |t| {
                const now = time.Instant.now().ns;
                timeout = if (t.deadline > now) t.deadline - now else 0;
            }
            if (timeout == null and self.in_flight == 0 and self.ready.is_empty() and !self.wake_from_threads) {
                #panic("io.Evented: everything is waiting and nothing can wake it (a deadlock; set .wake_from_threads if another thread wakes them)");
            }
            if (!self.ready.is_empty()) timeout = 0; // 取消时叫醒的：只收一下已经完成的，不等
            self.wait_os(timeout);
            const now = time.Instant.now().ns;
            while (self.timers.peek()) |t| {
                if (t.deadline > now) break;
                _ = self.timers.pop();
                if (self.dead_timers.remove(t.seq) != null) continue; // 被取消时已经叫醒了（可能都做完了）
                self.complete(t.op);
            }
        }
    }

    // 跑就绪队列里的一项：有栈协程恢复它（做完了收掉）；任务恢复它停着的帧，根帧做完了收掉任务单元、调它的 done
    fn run_ready(self: *Evented, r: Ready, main: *co.Fiber) void {
        if (r.fiber) |f| {
            f.resume();
            if (f.is_done() and f != main) {
                self.live -= 1;
                f.destroy();
            }
            return;
        }
        const t = r.task.?;
        self.cur_task = t;
        #coro_resume(r.frame.?);
        self.cur_task = null;
        if (#coro_done(t.root)) {
            self.live -= 1;
            unlink_task(t);
            const done = t.done;
            const ctx = t.ctx;
            mem.destroy(self.a, t);
            done(ctx);
        }
    }

    fn push_ready(self: *Evented, r: Ready) void {
        self.ready.push_back(self.a, r) catch #panic("io.Evented: out of memory");
    }

    fn on_loop(self: *Evented) bool {
        const cur = current_loop orelse return false;
        return cur == self;
    }

    // 在这个循环的协程里时是当前协程；不在是空
    fn me(self: *Evented) ?*co.Fiber {
        if (!self.on_loop()) return null;
        return co.current();
    }

    // 等系统的完成（最多 timeout 纳秒，空是一直等），完成的操作翻好结果、叫醒等它的
    fn wait_os(self: *Evented, timeout: ?u64) void {
        if (builtin.os == .windows) {
            var entries: [64]OverlappedEntry = undefined;
            var n: u32 = 0;
            var ms: u32 = 0xFFFFFFFF; // INFINITE
            if (timeout) |t| ms = #min((t + 999999) / 1000000, 0xFFFFFFFE) as u32;
            if (GetQueuedCompletionStatusEx(self.port, &entries, 64, &n, ms, 0) == 0) {
                if (GetLastError() == 258) return; // WAIT_TIMEOUT
                #panic("io.Evented: GetQueuedCompletionStatusEx failed");
            }
            for (entries[0 .. (n as usize)]) |entry| {
                if (entry.key == wake_key) { // 别的线程的 futex_wake：地址放在 OVERLAPPED 的位置上，字节数是 all
                    self.futex_wake_local(#ptr_from_int(*const u32, #int_from_ptr(entry.overlapped.?)), entry.bytes != 0);
                    continue;
                }
                const e = entry.overlapped.? as *EvOp;
                e.status = entry.internal as u32;
                e.bytes = entry.bytes;
                self.in_flight -= 1;
                self.complete(e);
            }
        } else if (self.ring.fd >= 0) {
            self.ring.wait(self, timeout);
        } else if (self.wake_fd >= 0) {
            // 没有 io_uring（老内核、容器里禁了、qemu-user）：在 eventfd 上 poll——常驻线程做完的、别的线程请叫的都经它叫醒，等到计时器到点为止
            var p = PollFd{ .fd = self.wake_fd, .events = 1, .revents = 0 }; // POLLIN
            const ms: i32 = if (timeout) |t| #min((t + 999999) / 1000000, 0x7FFFFFFF) as i32 else -1;
            if (poll(&p, 1, ms) > 0 and p.revents & 1 != 0) {
                var count: u64 = 0;
                _ = read(self.wake_fd, &count, 8); // 清掉计数
                self.drain_remote();
            }
        } else if (timeout) |t| {
            sleep_thread(.{ .ns = t });
        }
    }

    // ---------------------------------------------------------------- 不用等的 Io 方法

    pub fn open(self: *Evented, path: []const u8, opts: OpenOptions) FsError!File {
        if (builtin.os == .windows) {
            const f = try open_file(path, opts, true);
            const h = #ptr_from_int(*anyopaque, f.handle as usize);
            if (CreateIoCompletionPort(h, self.port, 0, 0) == null) {
                _ = CloseHandle(h);
                return error.access_denied;
            }
            self.files.put(self.a, f.handle, .{ .pos = 0, .append = opts.append }) catch {
                _ = CloseHandle(h);
                return error.out_of_memory;
            };
            return f;
        }
        return open_file(path, opts, false);
    }

    pub fn close(self: *Evented, f: File) void {
        if (builtin.os == .windows) _ = self.files.remove(f.handle);
        close_file(f);
    }

    // 一个有栈协程（放进就绪队列，循环接着跑它）；句柄就是它（做完以前有效）
    pub fn spawn(self: *Evented, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        const f = co.spawn_raw(.{ .stack_size = self.stack_size }, start, ctx) catch return error.out_of_memory;
        self.live += 1;
        self.push_ready(.{ .fiber = f, .frame = null, .task = null });
        return f;
    }

    // 一个任务单元（根帧放进就绪队列）；句柄是它的地址加 1（做完以前有效）。在这个循环跑的任务里起的挂在那个任务下面
    // （它被取消时一起取消；它已经取消了的话，起来的也是取消了的）
    pub fn spawn_task(self: *Evented, frame: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        const t = mem.create(self.a, TaskUnit) catch return error.out_of_memory;
        t.* = .{ .root = frame, .canceled = false, .wait = null, .done, .ctx, .parent = null, .first_child = null, .prev = null, .next = null };
        if (self.on_loop()) {
            if (self.cur_task) |p| {
                t.parent = p;
                t.next = p.first_child;
                if (p.first_child) |c| c.prev = t;
                p.first_child = t;
                t.canceled = p.canceled;
            }
        }
        self.live += 1;
        self.push_ready(.{ .fiber = null, .frame, .task = t });
        return #ptr_from_int(*anyopaque, #int_from_ptr(t) + 1);
    }

    //*
    取消一个协程 / 任务：置上标记；在睡的作废它的计时器、马上叫醒，在等系统的撤掉那个操作（Windows CancelIoEx、
    Linux IORING_OP_ASYNC_CANCEL），完成时它拿到 error.canceled；没在等的，下一个要等的操作直接返回 error.canceled。
    等 futex（Group.wait）、等另一个线程、等子进程的不算
    *//
    pub fn cancel(self: *Evented, unit: *anyopaque) void {
        var w: ?*EvOp = null;
        if (task_of(unit)) |t| {
            if (t.canceled) return;
            self.cancel_task(t);
            return;
        } else {
            const f = unit as *co.Fiber;
            if (f.canceled or f.is_done()) return;
            f.canceled = true;
            if (f.sched) |p| w = p as *EvOp;
        }
        self.cancel_wait(w);
    }

    // 取消一个任务和它下面的子任务（一路往下）
    fn cancel_task(self: *Evented, t: *TaskUnit) void {
        if (!t.canceled) {
            t.canceled = true;
            self.cancel_wait(t.wait);
        }
        var c = t.first_child;
        while (c) |x| {
            const next = x.next; // 取消可能叫醒它，但它做完要轮到它跑才摘：先拿下一个
            self.cancel_task(x);
            c = next;
        }
    }

    // 撤掉正在等的：在睡的作废计时器、马上叫醒；在等系统的撤掉那个操作
    fn cancel_wait(self: *Evented, w: ?*EvOp) void {
        const e = w orelse return;
        if (e.kind == .timer) {
            self.dead_timers.put(self.a, e.seq, true) catch #panic("io.Evented: out of memory");
            e.op.res = .canceled;
            self.wake(e);
        } else if (e.kind == .os) {
            if (builtin.os == .windows) {
                _ = CancelIoEx(#ptr_from_int(*anyopaque, e.handle), &e.ov);
            } else {
                self.ring.cancel(#int_from_ptr(e));
            }
        }
    }

    // 在循环的线程上直接叫；在别的线程上（run_blocking 的函数、别的线程里的 Queue.put……）请循环的线程去叫：
    // Windows 投一个 key 是 wake_key 的完成包，Linux 记进 remote_wakes、写 eventfd
    pub fn futex_wake(self: *Evented, addr: *const u32, all: bool) void {
        if (self.on_loop()) {
            self.futex_wake_local(addr, all);
            return;
        }
        if (builtin.os == .windows) {
            _ = PostQueuedCompletionStatus(self.port, if (all) 1 else 0, wake_key, #ptr_from_int(*WinOverlapped, #int_from_ptr(addr)));
        } else if (self.wake_fd >= 0) { // 没挂上：循环还没跑过，没有在等的
            {
                var g = self.remote_lock.lock();
                defer g.deinit();
                self.remote_wakes.push(self.a, .{ .addr, .all }) catch #panic("io.Evented: out of memory");
            }
            const one: u64 = 1;
            _ = write(self.wake_wr, &one, 8);
        }
        sync.futex_wake(addr, all); // 不在循环里等的（退回阻塞的做法）
    }

    fn futex_wake_local(self: *Evented, addr: *const u32, all: bool) void {
        var i: usize = 0;
        while (i < self.waiters.items.len) {
            if (self.waiters.items[i].addr != addr) {
                i += 1;
                continue;
            }
            const w = self.waiters.remove(i);
            self.complete(w.op);
            if (!all) break;
        }
        sync.futex_wake(addr, all); // 不在循环里等的（退回阻塞的做法）
    }

    pub fn tcp_listen(self: *Evented, addr: Address) NetError!Socket {
        const s = try tcp_listen_sync(addr);
        if (builtin.os == .windows) {
            self.adopt_socket(s, addr.v6) catch |e| {
                close_sock(s);
                return e;
            };
        }
        return s;
    }

    pub fn local_listen(self: *Evented, path: []const u8) NetError!Socket {
        const s = try local_listen_sync(path);
        if (builtin.os == .windows) {
            self.adopt_socket(s, false) catch |e| {
                close_sock(s);
                return e;
            };
        }
        return s;
    }

    pub fn udp_bind(self: *Evented, addr: Address) NetError!Socket {
        const s = try udp_bind_sync(addr);
        if (builtin.os == .windows) {
            self.adopt_socket(s, addr.v6) catch |e| {
                close_sock(s);
                return e;
            };
        }
        return s;
    }

    pub fn close_socket(self: *Evented, s: Socket) void {
        if (builtin.os == .windows) _ = self.socks.remove(s.handle);
        close_sock(s); // 还在等的操作带着错完成，等它们的照常醒
    }

    // Windows：overlapped 地打开目录、接完成端口；Linux：inotify 的 fd（读的时候交给 io_uring）
    pub fn watch_open(self: *Evented, path: []const u8) FsError!i64 {
        if (builtin.os == .windows) {
            const h = try watch_open_path(path, true);
            if (CreateIoCompletionPort(#ptr_from_int(*anyopaque, h as usize), self.port, 0, 0) == null) {
                _ = CloseHandle(#ptr_from_int(*anyopaque, h as usize));
                return error.access_denied;
            }
            return h;
        }
        return watch_open_path(path, false);
    }

    // Windows：父进程这头的管道是 overlapped 的，接到完成端口、记进文件表（像循环打开的文件一样读写）
    pub fn process_spawn(self: *Evented, cmd: *const Command) ProcessError!Child {
        var c = try spawn_child(cmd, builtin.os == .windows);
        if (builtin.os == .windows) {
            const ends = [3]?File{ c.stdin, c.stdout, c.stderr };
            for (ends) |end| {
                const f = end orelse continue;
                const h = #ptr_from_int(*anyopaque, f.handle as usize);
                var ok = CreateIoCompletionPort(h, self.port, 0, 0) != null;
                if (ok) self.files.put(self.a, f.handle, .{ .pos = 0, .append = false }) catch {
                    ok = false;
                };
                if (!ok) { // 接不上：收拾掉这个子进程
                    for (ends) |x| {
                        if (x) |y| self.close(y);
                    }
                    kill_child(&c);
                    _ = wait_blocking(&c);
                    return error.system_resources;
                }
            }
        }
        return c;
    }

    pub fn process_kill(self: *Evented, c: *Child) void {
        _ = self;
        kill_child(c);
    }

    // Windows：套接字接到完成端口上、记下
    fn adopt_socket(self: *Evented, s: Socket, v6: bool) NetError!void {
        if (CreateIoCompletionPort(#ptr_from_int(*anyopaque, s.handle as usize), self.port, 0, 0) == null) return error.system_resources;
        self.socks.put(self.a, s.handle, v6) catch return error.system_resources;
    }

    // Windows：循环建的套接字不要了（没接上、连不上）
    fn drop_socket(self: *Evented, s: Socket) void {
        _ = self.socks.remove(s.handle);
        close_sock(s);
    }

    // ---------------------------------------------------------------- 等的操作

    // 见 fs.bsl 的 Op：在这个循环跑的任务里 await 时挂起帧（返回 true）；别处在调用的地方等完
    pub fn submit(self: *Evented, op: *Op) bool {
        const e = ev_op(op);
        e.op = op;
        e.fiber = null;
        e.frame = null;
        e.task = null;
        e.pooled = false;
        if (op.frame) |h| {
            if (self.on_loop()) {
                if (self.cur_task) |t| {
                    if (t.canceled and cancelable(op.req)) {
                        op.res = canceled_res(op.req);
                        return false;
                    }
                    e.frame = h;
                    e.task = t;
                    if (!self.start(e)) return false;
                    t.wait = e;
                    return true;
                }
            }
        }
        self.wait_here(e);
        return false;
    }

    // 在调用的地方等完：在这个循环的有栈协程里让出；在循环跑的任务里是错（会卡住整个循环）；别处阻塞地做
    fn wait_here(self: *Evented, e: *EvOp) void {
        const op = e.op;
        if (self.me()) |fib| {
            if (fib.canceled and cancelable(op.req)) {
                op.res = canceled_res(op.req);
                return;
            }
            e.fiber = fib;
            if (!self.start(e)) return;
            fib.sched = e;
            co.park();
            return;
        }
        if (self.on_loop() and self.cur_task != null) #panic("io.Evented: a task running on the event loop waited with a blocking call (it would stall the loop); await the _op version");
        if (builtin.os == .windows) {
            const h: i64 = switch (op.req) {
                .read => |r| r.f.handle,
                .write => |w| w.f.handle,
                else => -1,
            };
            if (h != -1 and self.files.contains(h)) #panic("io.Evented: a file the loop opened was read or written outside its coroutines and tasks");
        }
        op.res = do_blocking(op.req);
    }

    // 一个操作做完了（在循环的线程上）：翻成 op.res，叫醒等它的
    fn complete(self: *Evented, e: *EvOp) void {
        if (e.pooled) self.after_pool(e) else self.finish(e);
        self.wake(e);
    }

    fn wake(self: *Evented, e: *EvOp) void {
        if (e.fiber) |f| {
            f.sched = null;
            self.push_ready(.{ .fiber = f, .frame = null, .task = null });
        } else {
            if (e.task) |t| t.wait = null;
            self.push_ready(.{ .fiber = null, .frame = e.frame, .task = e.task });
        }
    }

    // 等它的所在的单元被取消了没有
    fn unit_canceled(self: *Evented, e: *const EvOp) bool {
        _ = self;
        if (e.fiber) |f| return f.canceled;
        if (e.task) |t| return t.canceled;
        return false;
    }

    // 开始一个操作，返回 true（做完时 complete）；马上有结果的填好 op.res 返回 false
    fn start(self: *Evented, e: *EvOp) bool {
        const op = e.op;
        switch (op.req) {
            .sleep => |d| {
                self.seq += 1;
                e.seq = self.seq;
                e.kind = .timer;
                self.timers.push(self.a, .{ .deadline = time.Instant.now().ns + d.ns, .seq = e.seq, .op = e }) catch #panic("io.Evented: out of memory");
                op.res = .done;
                return true;
            },
            .futex_wait => |w| {
                op.res = .done;
                if (#atomic_load(w.addr, .acquire) != w.expect) return false;
                e.kind = .futex;
                self.waiters.push(self.a, .{ .addr = w.addr, .op = e }) catch #panic("io.Evented: out of memory");
                return true;
            },
            .read => |r| return self.start_rw(e, r.f, #int_from_ptr(r.buf.ptr), r.buf.len, r.offset, false),
            .write => |w| return self.start_rw(e, w.f, #int_from_ptr(w.data.ptr), w.data.len, w.offset, true),
            .watch_read => |w| return self.start_watch(e, w),
            .accept => |l| return self.start_accept(e, l, false),
            .local_accept => |l| return self.start_accept(e, l, true),
            .connect => |a| return self.start_connect(e, a),
            .local_connect => |p| return self.start_local_connect(e, p),
            .recv => |r| return self.start_sock(e, r.s, #int_from_ptr(r.buf.ptr), r.buf.len, false),
            .send => |s| return self.start_sock(e, s.s, #int_from_ptr(s.data.ptr), s.data.len, true),
            .send_to => |s| return self.start_send_to(e, s),
            .recv_from => |r| return self.start_recv_from(e, r),
            .process_wait => |c| return self.start_process_wait(e, c),
            .call => return self.to_pool(e),
        }
    }

    // 系统做完了：把 Windows 的状态 / Linux 的 res 翻成 op.res
    fn finish(self: *Evented, e: *EvOp) void {
        const op = e.op;
        switch (op.req) {
            .sleep, .futex_wait, .call => {},
            .read => |r| op.res = .{ .n = self.finish_rw(e, r.f, r.offset, false) },
            .write => |w| op.res = .{ .n = self.finish_rw(e, w.f, w.offset, true) },
            .watch_read => op.res = .{ .n = self.finish_watch(e) },
            .accept => |l| op.res = .{ .sock = self.finish_accept(e, l, false) },
            .local_accept => |l| op.res = .{ .sock = self.finish_accept(e, l, true) },
            .connect => op.res = .{ .sock = self.finish_connect(e, true) },
            .local_connect => op.res = .{ .sock = self.finish_connect(e, false) },
            .recv => |r| op.res = .{ .sent = self.finish_sock(e, r.s) },
            .send => |s| op.res = .{ .sent = self.finish_sock(e, s.s) },
            .send_to => |s| op.res = .{ .sent = self.finish_sock(e, s.s) },
            .recv_from => |r| op.res = .{ .dgram = self.finish_recv_from(e, r.s) },
            .process_wait => |c| op.res = .{ .exit = self.finish_process_wait(e, c) },
        }
    }

    // 就地阻塞地做（不是循环建的句柄、没有 io_uring、拿不到扩展函数时）
    fn done_here(self: *Evented, e: *EvOp) bool {
        _ = self;
        e.op.res = do_blocking(e.op.req);
        return false;
    }

    fn fail_sock(self: *Evented, e: *EvOp, err: NetError) bool {
        _ = self;
        e.op.res = .{ .sock = err };
        return false;
    }

    // 交给了系统：计进在飞的，取消时撤
    fn pending_os(self: *Evented, e: *EvOp) bool {
        self.in_flight += 1;
        e.kind = .os;
        return true;
    }

    // 文件的读写：Windows 是 overlapped 的 ReadFile / WriteFile 交给完成端口（同步做完的也照样有完成包），顺序读写的位置记在循环里；
    // Linux 是 io_uring 的 READ / WRITE（no_offset 就是 -1：用文件自己的位置）；不是循环打开的文件（Windows）、没有 io_uring 时就地做
    fn start_rw(self: *Evented, e: *EvOp, f: File, addr: usize, len: usize, offset: u64, is_write: bool) bool {
        if (builtin.os == .windows) {
            var off = offset;
            if (offset == no_offset) {
                const at = self.files.get(f.handle) orelse return self.done_here(e);
                off = if (is_write and at.append) 0xFFFFFFFFFFFFFFFF else at.pos; // 两半都是 0xFFFFFFFF：接在末尾
            } else if (!self.files.contains(f.handle)) {
                return self.done_here(e);
            }
            e.ov = zero_ov(off);
            e.handle = f.handle as usize;
            const h = #ptr_from_int(*anyopaque, f.handle as usize);
            const n = #min(len, 0x40000000) as u32;
            const ok = if (is_write) WriteFileEx(h, addr, n, null, &e.ov) else ReadFileEx(h, addr, n, null, &e.ov);
            if (ok == 0) {
                const err = GetLastError();
                if (err != 997) { // ERROR_IO_PENDING
                    e.op.res = .{ .n = win_rw_failed(err, is_write) };
                    return false;
                }
            }
            return self.pending_os(e);
        } else {
            if (self.ring.fd < 0) return self.to_pool(e);
            self.ring.submit(#int_from_ptr(e), if (is_write) 23 else 22, f.handle as i32, addr, #min(len, 0x7FFFF000) as u32, offset, 0); // IORING_OP_WRITE / READ
            return self.pending_os(e);
        }
    }

    fn finish_rw(self: *Evented, e: *EvOp, f: File, offset: u64, is_write: bool) FsError!usize {
        if (builtin.os == .windows) {
            var n: usize = 0;
            if (e.status == 0) {
                n = e.bytes as usize;
            } else if (e.status == 0xC0000120) { // STATUS_CANCELLED
                return error.canceled;
            } else if (e.status == 0xC0000011 or (e.status == 0xC000014B and !is_write)) { // STATUS_END_OF_FILE、STATUS_PIPE_BROKEN
                return 0;
            } else if (e.status == 0xC000007F) { // STATUS_DISK_FULL
                return error.no_space;
            } else {
                return if (is_write) error.write_failed else error.read_failed;
            }
            if (offset == no_offset) {
                if (self.files.get_ptr(f.handle)) |p| p.pos += n; // 等的时候表可能变过：重新找
            }
            return n;
        }
        if (e.res >= 0) return e.res as usize;
        if (e.res == -125 or self.unit_canceled(e)) return error.canceled; // ECANCELED
        if (-e.res == 28) return error.no_space; // ENOSPC
        return if (is_write) error.write_failed else error.read_failed;
    }

    // 文件监视：Windows 是 overlapped 的 ReadDirectoryChangesW；Linux 是读 inotify 的 fd（同文件的读）
    fn start_watch(self: *Evented, e: *EvOp, w: WatchReq) bool {
        if (builtin.os == .windows) {
            e.ov = zero_ov(0);
            e.handle = w.h as usize;
            if (ReadDirectoryChangesW(#ptr_from_int(*anyopaque, w.h as usize), w.buf.ptr, #min(w.buf.len, 0x10000) as u32, if (w.recursive) 1 else 0, watch_filter, null, &e.ov, null) == 0) {
                e.op.res = .{ .n = error.read_failed };
                return false;
            }
            return self.pending_os(e);
        } else {
            return self.start_rw(e, File{ .handle = w.h }, #int_from_ptr(w.buf.ptr), w.buf.len, no_offset, false);
        }
    }

    fn finish_watch(self: *Evented, e: *EvOp) FsError!usize {
        if (builtin.os == .windows) {
            if (e.status == 0x10C) return 0; // STATUS_NOTIFY_ENUM_DIR：系统的缓冲满了
            if (e.status == 0xC0000120) return error.canceled;
            if (e.status != 0) return error.read_failed;
            return e.bytes as usize;
        }
        return self.finish_rw(e, File{ .handle = -1 }, 0, false);
    }

    // accept：Windows 是 AcceptEx（新的套接字先建好、两个地址放在 scratch 里）；本地的不支持 AcceptEx 时交给常驻线程；
    // Linux 是 io_uring 的 ACCEPT
    fn start_accept(self: *Evented, e: *EvOp, l: Socket, local: bool) bool {
        if (builtin.os == .windows) {
            var v6 = false;
            if (local) {
                if (!self.socks.contains(l.handle)) return self.to_pool(e);
            } else {
                v6 = self.socks.get(l.handle) orelse return self.done_here(e);
            }
            if (self.accept_ex == 0) self.accept_ex = load_ext(l, &wsaid_acceptex);
            if (self.accept_ex == 0) return if (local) self.to_pool(e) else self.done_here(e);
            const s = (if (local) new_local_socket() else new_socket(v6)) catch |err| return self.fail_sock(e, err);
            e.aux = s.handle as usize;
            e.v6 = v6;
            e.handle = l.handle as usize;
            e.ov = zero_ov(0);
            const addr_len: u32 = if (local) 126 else 44; // 各 sockaddr_un / sockaddr_in6 + 16
            const accept_ex = #ptr_from_int(*fn (u64, u64, usize, u32, u32, u32, ?*u32, *WinOverlapped) i32, self.accept_ex);
            if (accept_ex(l.handle as u64, s.handle as u64, #int_from_ptr(&e.scratch), 0, addr_len, addr_len, null, &e.ov) == 0) {
                const err = WSAGetLastError();
                if (err != 997) { // WSA_IO_PENDING
                    close_sock(s);
                    if (local and (err == 10045 or err == 10022)) return self.to_pool(e); // WSAEOPNOTSUPP / WSAEINVAL
                    return self.fail_sock(e, net_error_code(err));
                }
            }
            return self.pending_os(e);
        } else {
            if (self.ring.fd < 0) return self.to_pool(e);
            self.ring.submit(#int_from_ptr(e), 13, l.handle as i32, 0, 0, 0, 0x80000); // IORING_OP_ACCEPT，accept_flags = SOCK_CLOEXEC
            return self.pending_os(e);
        }
    }

    fn finish_accept(self: *Evented, e: *EvOp, l: Socket, local: bool) NetError!Socket {
        if (builtin.os == .windows) {
            const s = Socket{ .handle = e.aux as i64 };
            if (e.status != 0) {
                const err = if (e.status == 0xC0000120) error.canceled else overlapped_error(l, &e.ov); // STATUS_CANCELLED
                close_sock(s);
                return err;
            }
            var lh: u64 = l.handle as u64;
            _ = win_setsockopt_ev(s.handle as u64, 0xFFFF, 0x700B, &lh, 8); // SOL_SOCKET、SO_UPDATE_ACCEPT_CONTEXT
            if (!local) set_nodelay(s);
            self.adopt_socket(s, e.v6) catch |err| {
                close_sock(s);
                return err;
            };
            return s;
        }
        if (e.res < 0) return if (e.res == -125 or self.unit_canceled(e)) error.canceled else net_error_code(-e.res);
        const s = Socket{ .handle = e.res as i64 };
        if (!local) set_nodelay(s);
        return s;
    }

    // TCP 的 connect：Windows 是 ConnectEx（要先绑一个地址、接上完成端口）；Linux 是 io_uring 的 CONNECT。地址放在 scratch 里
    fn start_connect(self: *Evented, e: *EvOp, addr: Address) bool {
        if (builtin.os != .windows and self.ring.fd < 0) return self.to_pool(e);
        const s = new_socket(addr.v6) catch |err| return self.fail_sock(e, err);
        const sa = &e.scratch as *SockAddr;
        sa.* = to_sockaddr(addr);
        e.aux = s.handle as usize;
        if (builtin.os == .windows) {
            bind_sock(s, Address{ .v6 = addr.v6, .ip = #zero([16]u8), .port = 0 }) catch |err| {
                close_sock(s);
                return self.fail_sock(e, err);
            };
            if (self.connect_ex == 0) self.connect_ex = load_ext(s, &wsaid_connectex);
            if (self.connect_ex == 0) {
                close_sock(s);
                return self.fail_sock(e, error.net_failed);
            }
            self.adopt_socket(s, addr.v6) catch |err| {
                close_sock(s);
                return self.fail_sock(e, err);
            };
            e.handle = s.handle as usize;
            e.ov = zero_ov(0);
            const connect_ex = #ptr_from_int(*fn (u64, *const [28]u8, i32, usize, u32, ?*u32, *WinOverlapped) i32, self.connect_ex);
            if (connect_ex(s.handle as u64, &sa.bytes, sa.len, 0, 0, null, &e.ov) == 0) {
                const err = WSAGetLastError();
                if (err != 997) {
                    self.drop_socket(s);
                    return self.fail_sock(e, net_error_code(err));
                }
            }
            return self.pending_os(e);
        } else {
            self.ring.submit(#int_from_ptr(e), 16, s.handle as i32, #int_from_ptr(&sa.bytes), 0, sa.len as u64, 0); // IORING_OP_CONNECT：off 放地址的长度
            return self.pending_os(e);
        }
    }

    // 本地的 connect：Windows 交给常驻线程（ConnectEx 不支持 AF_UNIX，本地的连接马上有结果），做完再接完成端口；Linux 是 io_uring 的 CONNECT
    fn start_local_connect(self: *Evented, e: *EvOp, path: []const u8) bool {
        if (builtin.os == .windows) {
            return self.to_pool(e);
        } else {
            if (self.ring.fd < 0) return self.to_pool(e);
            const u = &e.scratch as *UnixAddr;
            u.* = unix_sockaddr(path) catch |err| return self.fail_sock(e, err);
            const s = new_local_socket() catch |err| return self.fail_sock(e, err);
            e.aux = s.handle as usize;
            self.ring.submit(#int_from_ptr(e), 16, s.handle as i32, #int_from_ptr(&u.bytes), 0, u.len as u64, 0); // IORING_OP_CONNECT
            return self.pending_os(e);
        }
    }

    fn finish_connect(self: *Evented, e: *EvOp, tcp: bool) NetError!Socket {
        const s = Socket{ .handle = e.aux as i64 };
        if (builtin.os == .windows) {
            if (e.status != 0) {
                const err = if (e.status == 0xC0000120) error.canceled else overlapped_error(s, &e.ov);
                self.drop_socket(s);
                return err;
            }
            _ = win_setsockopt_ev(s.handle as u64, 0xFFFF, 0x7010, null, 0); // SO_UPDATE_CONNECT_CONTEXT
        } else if (e.res < 0) {
            close_sock(s);
            return if (e.res == -125 or self.unit_canceled(e)) error.canceled else net_error_code(-e.res);
        }
        if (tcp) set_nodelay(s);
        return s;
    }

    // 收发：Windows 是 overlapped 的 WSARecv / WSASend（WsaBuf 和 flags 放在 scratch 里），Linux 是 io_uring 的 RECV / SEND（MSG_NOSIGNAL）；
    // 不是循环建的套接字（Windows）、没有 io_uring 时就地做
    fn start_sock(self: *Evented, e: *EvOp, s: Socket, addr: usize, len: usize, is_send: bool) bool {
        if (builtin.os == .windows) {
            if (!self.socks.contains(s.handle)) return self.done_here(e);
            const sc = &e.scratch as *SockScratch;
            sc.wb = WsaBuf{ .len = #min(len, 0x40000000) as u32, .buf = addr };
            sc.flags = 0;
            e.handle = s.handle as usize;
            e.ov = zero_ov(0);
            const r = if (is_send) WSASend(s.handle as u64, &sc.wb, 1, null, 0, &e.ov, null) else WSARecv(s.handle as u64, &sc.wb, 1, null, &sc.flags, &e.ov, null);
            if (r != 0) {
                const err = WSAGetLastError();
                if (err != 997) {
                    e.op.res = .{ .sent = net_error_code(err) };
                    return false;
                }
            }
            return self.pending_os(e);
        } else {
            if (self.ring.fd < 0) return self.to_pool(e);
            self.ring.submit(#int_from_ptr(e), if (is_send) 26 else 27, s.handle as i32, addr, #min(len, 0x7FFFF000) as u32, 0, if (is_send) 0x4000 else 0); // IORING_OP_SEND / RECV
            return self.pending_os(e);
        }
    }

    // 收发、UDP 发的结果：字节数
    fn finish_sock(self: *Evented, e: *EvOp, s: Socket) NetError!usize {
        if (builtin.os == .windows) {
            if (e.status != 0) return if (e.status == 0xC0000120) error.canceled else overlapped_error(s, &e.ov);
            return e.bytes as usize;
        }
        if (e.res < 0) return if (e.res == -125 or self.unit_canceled(e)) error.canceled else net_error_code(-e.res);
        return e.res as usize;
    }

    // UDP 发：Windows 是 overlapped 的 WSASendTo；Linux 是 io_uring 的 SENDMSG（msghdr、iovec、对方的地址都在 scratch 里）
    fn start_send_to(self: *Evented, e: *EvOp, r: SendToReq) bool {
        if (builtin.os == .windows and !self.socks.contains(r.s.handle)) return self.done_here(e);
        if (builtin.os != .windows and self.ring.fd < 0) return self.to_pool(e);
        const u = &e.scratch as *UdpScratch;
        u.sa = to_sockaddr(r.to);
        if (builtin.os == .windows) {
            u.wb = WsaBuf{ .len = #min(r.data.len, 0x40000000) as u32, .buf = #int_from_ptr(r.data.ptr) };
            e.handle = r.s.handle as usize;
            e.ov = zero_ov(0);
            if (WSASendTo(r.s.handle as u64, &u.wb, 1, null, 0, &u.sa.bytes, u.sa.len, &e.ov, null) != 0) {
                const err = WSAGetLastError();
                if (err != 997) {
                    e.op.res = .{ .sent = net_error_code(err) };
                    return false;
                }
            }
            return self.pending_os(e);
        } else {
            u.iov = Iovec{ .base = #int_from_ptr(r.data.ptr), .len = r.data.len };
            u.msg = #zero(MsgHdr);
            u.msg.name = #int_from_ptr(&u.sa.bytes);
            u.msg.namelen = u.sa.len as u32;
            u.msg.iov = #int_from_ptr(&u.iov);
            u.msg.iovlen = 1;
            self.ring.submit(#int_from_ptr(e), 9, r.s.handle as i32, #int_from_ptr(&u.msg), 1, 0, 0); // IORING_OP_SENDMSG
            return self.pending_os(e);
        }
    }

    // UDP 收：Windows 是 overlapped 的 WSARecvFrom；Linux 是 io_uring 的 RECVMSG（发来的地址写在 scratch 里，等到完成才离开）
    fn start_recv_from(self: *Evented, e: *EvOp, r: RecvReq) bool {
        if (builtin.os == .windows and !self.socks.contains(r.s.handle)) return self.done_here(e);
        if (builtin.os != .windows and self.ring.fd < 0) return self.to_pool(e);
        const u = &e.scratch as *UdpScratch;
        u.from = #zero([28]u8);
        if (builtin.os == .windows) {
            u.wb = WsaBuf{ .len = #min(r.buf.len, 0x40000000) as u32, .buf = #int_from_ptr(r.buf.ptr) };
            u.flags = 0;
            u.from_len = 28;
            e.handle = r.s.handle as usize;
            e.ov = zero_ov(0);
            if (WSARecvFrom(r.s.handle as u64, &u.wb, 1, null, &u.flags, &u.from, &u.from_len, &e.ov, null) != 0) {
                const err = WSAGetLastError();
                if (err != 997 and err != 10040) { // WSA_IO_PENDING、WSAEMSGSIZE（完成包照样来）
                    e.op.res = .{ .dgram = net_error_code(err) };
                    return false;
                }
            }
            return self.pending_os(e);
        } else {
            u.iov = Iovec{ .base = #int_from_ptr(r.buf.ptr), .len = r.buf.len };
            u.msg = #zero(MsgHdr);
            u.msg.name = #int_from_ptr(&u.from);
            u.msg.namelen = 28;
            u.msg.iov = #int_from_ptr(&u.iov);
            u.msg.iovlen = 1;
            self.ring.submit(#int_from_ptr(e), 10, r.s.handle as i32, #int_from_ptr(&u.msg), 1, 0, 0); // IORING_OP_RECVMSG
            return self.pending_os(e);
        }
    }

    fn finish_recv_from(self: *Evented, e: *EvOp, s: Socket) NetError!Datagram {
        const u = &e.scratch as *UdpScratch;
        const unknown = Address.ip4(0, 0, 0, 0, 0);
        if (builtin.os == .windows) {
            if (e.status == 0x80000005) return Datagram{ .len = u.wb.len as usize, .from = sockaddr_address(&u.from) orelse unknown }; // STATUS_BUFFER_OVERFLOW：截断了
            if (e.status != 0) return if (e.status == 0xC0000120) error.canceled else overlapped_error(s, &e.ov);
            return Datagram{ .len = e.bytes as usize, .from = sockaddr_address(&u.from) orelse unknown };
        }
        if (e.res < 0) return if (e.res == -125 or self.unit_canceled(e)) error.canceled else net_error_code(-e.res);
        return Datagram{ .len = e.res as usize, .from = sockaddr_address(&u.from) orelse unknown };
    }

    // 等子进程结束（不响应取消）：Windows 登记线程池的等待（进程结束时回调把这个操作投进完成端口），
    // Linux 把 pidfd 交给 io_uring 等可读；登记不了时就地阻塞地等
    fn start_process_wait(self: *Evented, e: *EvOp, c: *Child) bool {
        if (builtin.os == .windows) {
            e.ov = zero_ov(0);
            e.port = self.port;
            var wh: ?*anyopaque = null;
            if (RegisterWaitForSingleObject(&wh, #ptr_from_int(*anyopaque, c.handle as usize), process_exited, e, 0xFFFFFFFF, 0x8) == 0) return self.done_here(e); // WT_EXECUTEONLYONCE
            e.aux = #int_from_ptr(wh.?);
        } else {
            if (self.ring.fd < 0) return self.to_pool(e);
            const pidfd = syscall(434, c.handle as i32, 0 as u32) as i32; // pidfd_open（5.3 以后）
            if (pidfd < 0) return self.done_here(e);
            e.aux = pidfd as usize;
            self.ring.submit(#int_from_ptr(e), 6, pidfd, 0, 0, 0, 1); // IORING_OP_POLL_ADD，POLLIN：进程结束时 pidfd 可读
        }
        e.kind = .uncancelable;
        self.in_flight += 1;
        return true;
    }

    fn finish_process_wait(self: *Evented, e: *EvOp, c: *Child) u32 {
        _ = self;
        if (builtin.os == .windows) {
            _ = UnregisterWaitEx(#ptr_from_int(*anyopaque, e.aux), #ptr_from_int(*anyopaque, 0xFFFFFFFFFFFFFFFF)); // 等回调返回（它已经投过完成包了）
            return finish_windows(c);
        } else {
            _ = close(e.aux as i32);
            return wait_blocking(c); // 已经结束了：waitpid 马上收掉
        }
    }

    // ---------------------------------------------------------------- 交给常驻线程

    //*
    交给常驻线程阻塞地做（call 跑它的函数，别的照 do_blocking），等的这边让出；做完时 Windows 投完成包、Linux 写 eventfd 叫醒循环。
    常驻线程第一次用时起，都忙着时再加，最多 pool_max 个；Linux 建不了 eventfd（叫不醒循环）、一个线程都起不了时就地做
    *//
    fn to_pool(self: *Evented, e: *EvOp) bool {
        if (builtin.os != .windows and !self.arm_wake()) return self.done_here(e);
        e.ev = self;
        e.ov = zero_ov(0);
        e.pooled = true;
        var queued = false;
        {
            var g = self.pool_lock.lock();
            defer g.deinit();
            const n = self.pool_threads.items.len;
            if (n < pool_max and self.pool_busy + self.pool_jobs.len() >= n) { // 都忙着：再起一个
                if (thread.spawn(mem.gpa(), .{}, pool_worker, .{self})) |t| {
                    self.pool_threads.push(self.a, t) catch #panic("io.Evented: out of memory");
                } else |_| {}
            }
            if (self.pool_threads.items.len > 0) {
                self.pool_jobs.push_back(self.a, e) catch #panic("io.Evented: out of memory");
                queued = true;
            }
        }
        if (!queued) {
            e.pooled = false;
            return self.done_here(e);
        }
        e.kind = .uncancelable;
        self.in_flight += 1;
        self.pool_sem.release(1);
        return true;
    }

    // 常驻线程做完的（结果已经在 op.res 里）：Windows 上本地套接字连上、accept 到的接到完成端口上
    fn after_pool(self: *Evented, e: *EvOp) void {
        if (builtin.os == .windows) {
            switch (e.op.req) {
                .local_connect, .local_accept => {
                    const s = e.op.res.sock catch return;
                    self.adopt_socket(s, false) catch |err| {
                        close_sock(s);
                        e.op.res = .{ .sock = err };
                    };
                },
                else => {},
            }
        }
    }

    // 从别的线程叫醒循环里等着的（它已经计进 in_flight）：Windows 把它投进完成端口，Linux 记进 remote、写 eventfd。
    // 叫完就不能再碰 e（等它的可能已经接着跑了）
    fn wake_from_thread(self: *Evented, e: *EvOp) void {
        if (builtin.os == .windows) {
            _ = PostQueuedCompletionStatus(self.port, 0, 0, &e.ov);
        } else {
            {
                var g = self.remote_lock.lock();
                defer g.deinit();
                self.remote.push(self.a, e) catch #panic("io.Evented: out of memory");
            }
            const one: u64 = 1;
            _ = write(self.wake_wr, &one, 8);
        }
    }

    // Linux：建 eventfd、在环里挂上对它的 READ（user_data 是 1，完成时 wait 认得）；在 run 以后第一次用时做（要地址不再变的 wake_buf）。
    // 没有 io_uring 时只建 eventfd，wait_os 在它上面 poll
    fn arm_wake(self: *Evented) bool {
        if (self.wake_fd < 0) {
            if (posix.darwin) { // macOS 没有 eventfd：管道（写 8 个字节叫醒一次，poll 读端）
                var fds: [2]i32 = .{ -1, -1 };
                if (posix.pipe_cloexec(&fds) != 0) return false;
                self.wake_fd = fds[0];
                self.wake_wr = fds[1];
            } else {
                self.wake_fd = eventfd(0, 0x80000); // EFD_CLOEXEC
                if (self.wake_fd < 0) return false;
                self.wake_wr = self.wake_fd;
            }
        }
        if (self.ring.fd < 0) return true;
        if (!self.wake_armed) {
            self.ring.submit(wake_mark, 22, self.wake_fd, #int_from_ptr(&self.wake_buf), 8, 0, 0); // IORING_OP_READ
            self.wake_armed = true;
        }
        return true;
    }

    // Linux：eventfd 可读了：常驻线程做完的叫醒、别的线程请叫的 futex 叫了，再把 READ 挂上
    fn drain_remote(self: *Evented) void {
        var finished: List(*EvOp) = .{};
        defer finished.deinit(self.a);
        var wakes: List(RemoteWake) = .{};
        defer wakes.deinit(self.a);
        {
            var g = self.remote_lock.lock();
            defer g.deinit();
            finished.append_slice(self.a, self.remote.items) catch #panic("io.Evented: out of memory");
            self.remote.clear();
            wakes.append_slice(self.a, self.remote_wakes.items) catch #panic("io.Evented: out of memory");
            self.remote_wakes.clear();
        }
        for (finished.items) |e| { // 放了锁再叫
            self.in_flight -= 1;
            self.complete(e);
        }
        for (wakes.items) |w| self.futex_wake_local(w.addr, w.all);
        self.wake_armed = false;
        _ = self.arm_wake();
    }
};

// Evented.run 收 async fn：主协程把它当任务起起来、等它做完
const TaskMain(F: type, A: type) = struct {
    fn main(io: Io, a: mem.Allocator, f: F, args: A) ResultOf(F) {
        const fut = future(io, a, f, args) catch #panic("io.Evented.run: out of memory for the task");
        if (ResultOf(F) == void) {
            fut.wait();
        } else {
            return fut.wait();
        }
    }
};

// Windows 读写文件没交出去时的错误
fn win_rw_failed(err: u32, is_write: bool) FsError!usize {
    if ((err == 38 or err == 109) and !is_write) return 0; // ERROR_HANDLE_EOF、ERROR_BROKEN_PIPE（管道的另一头关了）
    if (err == 112) return error.no_space; // ERROR_DISK_FULL
    return if (is_write) error.write_failed else error.read_failed;
}

// ---------------------------------------------------------------- Windows：IOCP

const WinOverlapped = struct { internal: u64, internal_high: u64, offset: u32, offset_high: u32, event: ?*anyopaque };
const OverlappedEntry = struct { key: usize, overlapped: ?*WinOverlapped, internal: usize, bytes: u32 };

const pool_max: usize = 4;

// 别的线程请循环的线程叫的 futex；Windows 上这种完成包的 key（别的都是 0）
const RemoteWake = struct { addr: *const u32, all: bool };
const wake_key: usize = 1;

// 常驻线程：等活、阻塞地做、叫醒等它的；deinit 时退出
fn pool_worker(ev: *Evented) void {
    while (true) {
        ev.pool_sem.acquire();
        var job: *EvOp = undefined;
        {
            var g = ev.pool_lock.lock();
            defer g.deinit();
            if (ev.pool_stop) return;
            job = ev.pool_jobs.pop_front() orelse continue;
            ev.pool_busy += 1;
        }
        job.op.res = do_blocking(job.op.req);
        {
            var g = ev.pool_lock.lock();
            defer g.deinit();
            ev.pool_busy -= 1;
        }
        ev.wake_from_thread(job); // 之后不再碰 job（在协程的栈上 / 任务的帧里，等它的可能已经接着跑了）
    }
}

// Linux：挂在环里的 eventfd 的 READ 的 user_data（EvOp 的地址至少按 8 对齐，取消请求是 0）
const wake_mark: usize = 1;

// 子进程结束时在线程池的线程上跑（C 的约定）：只把等它的操作投进完成端口，别的都在循环的线程上做
fn process_exited(ctx: ?*anyopaque, timed_out: u8) void {
    _ = timed_out;
    const e = ctx.? as *EvOp;
    _ = PostQueuedCompletionStatus(e.port, 0, 0, &e.ov);
}

fn zero_ov(offset: u64) WinOverlapped {
    return .{ .internal = 0, .internal_high = 0, .offset = #trunc(u32, offset), .offset_high = #trunc(u32, offset >> 32), .event = null };
}

// 套接字的 overlapped 操作带着错完成：经 WSAGetOverlappedResult 拿 WSA 的错误号
fn overlapped_error(s: Socket, ov: *WinOverlapped) NetError {
    var bytes: u32 = 0;
    var flags: u32 = 0;
    if (WSAGetOverlappedResult(s.handle as u64, ov, &bytes, 0, &flags) != 0) return error.net_failed;
    return net_error_code(WSAGetLastError());
}

// AcceptEx / ConnectEx 不在 ws2_32 里直接导出：经 WSAIoctl(SIO_GET_EXTENSION_FUNCTION_POINTER) 拿地址
const Guid = struct { a: u32, b: u16, c: u16, d: [8]u8 };
const wsaid_acceptex = Guid{ .a = 0xb5367df1, .b = 0xcbac, .c = 0x11cf, .d = .{ 0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92 } };
const wsaid_connectex = Guid{ .a = 0x25a207b9, .b = 0xddf3, .c = 0x4660, .d = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e } };

fn load_ext(s: Socket, id: *const Guid) usize {
    var out: usize = 0;
    var bytes: u32 = 0;
    if (WSAIoctl(s.handle as u64, 0xC8000006, id, 16, &out, 8, &bytes, null, null) != 0) return 0;
    return out;
}

const WsaBuf = struct { len: u32, buf: usize };

extern fn WSASendTo(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: u32, to: *const [28]u8, to_len: i32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSARecvFrom(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: *u32, from: *[28]u8, from_len: *i32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSAIoctl(s: u64, code: u32, input: *const Guid, in_len: u32, output: *usize, out_len: u32, bytes: *u32, ov: ?*WinOverlapped, done: ?*anyopaque) i32;
extern fn WSARecv(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: *u32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSASend(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: u32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSAGetOverlappedResult(s: u64, ov: *WinOverlapped, bytes: *u32, wait: i32, flags: *u32) i32;
extern fn WSAGetLastError() i32;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
@link_name("setsockopt") extern fn win_setsockopt_ev(s: u64, level: i32, name: i32, val: ?*const anyopaque, len: i32) i32;
extern fn CreateIoCompletionPort(h: ?*anyopaque, port: ?*anyopaque, key: usize, threads: u32) ?*anyopaque;
extern fn CancelIoEx(h: ?*anyopaque, ov: ?*WinOverlapped) i32;
extern fn ReadDirectoryChangesW(h: ?*anyopaque, buf: [*]u8, len: u32, subtree: i32, filter: u32, got: ?*u32, ov: *WinOverlapped, routine: ?*anyopaque) i32;
extern fn RegisterWaitForSingleObject(wait: *?*anyopaque, h: ?*anyopaque, callback: *fn (?*anyopaque, u8) void, ctx: ?*anyopaque, ms: u32, flags: u32) i32;
extern fn UnregisterWaitEx(wait: ?*anyopaque, done: ?*anyopaque) i32;
extern fn PostQueuedCompletionStatus(port: ?*anyopaque, bytes: u32, key: usize, ov: ?*WinOverlapped) i32;
extern fn GetQueuedCompletionStatusEx(port: ?*anyopaque, entries: [*]OverlappedEntry, n: u32, removed: *u32, ms: u32, alertable: i32) i32;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetLastError() u32;
// 同 fs.bsl 的 ReadFile / WriteFile，换了参数类型（OVERLAPPED 是这里的，读到几个不要）
@link_name("ReadFile") extern fn ReadFileEx(h: ?*anyopaque, buf: usize, n: u32, got: ?*u32, ov: *WinOverlapped) i32;
@link_name("WriteFile") extern fn WriteFileEx(h: ?*anyopaque, data: usize, n: u32, put: ?*u32, ov: *WinOverlapped) i32;

// ---------------------------------------------------------------- Linux：io_uring（直接用系统调用，不靠 liburing）

const Sqe = struct { // struct io_uring_sqe（64 字节）
    opcode: u8,
    flags: u8,
    ioprio: u16,
    fd: i32,
    off: u64,
    addr: u64,
    len: u32,
    rw_flags: u32,
    user_data: u64,
    buf_index: u16,
    personality: u16,
    splice_fd_in: i32,
    addr3: u64,
    pad: u64,
};
const Cqe = struct { user_data: u64, res: i32, flags: u32 };
const SqOffsets = struct { head: u32, tail: u32, ring_mask: u32, ring_entries: u32, flags: u32, dropped: u32, array: u32, resv1: u32, user_addr: u64 };
const CqOffsets = struct { head: u32, tail: u32, ring_mask: u32, ring_entries: u32, overflow: u32, cqes: u32, flags: u32, resv1: u32, user_addr: u64 };
const UringParams = struct {
    sq_entries: u32,
    cq_entries: u32,
    flags: u32,
    sq_thread_cpu: u32,
    sq_thread_idle: u32,
    features: u32,
    wq_fd: u32,
    resv: [3]u32,
    sq_off: SqOffsets,
    cq_off: CqOffsets,
};
const GetEventsArg = struct { sigmask: u64, sigmask_sz: u32, pad: u32, ts: u64 };
const KTimespec = struct { sec: i64, nsec: i64 };
const Iovec = struct { base: usize, len: usize };
const MsgHdr = struct { name: usize, namelen: u32, iov: usize, iovlen: usize, control: usize, controllen: usize, flags: i32 }; // struct msghdr（56 字节）

// 环都是共享映射：地址存成整数，用到时按偏移取（内核那边并发地读写头尾，按 acquire / release 读写）
const Uring = struct {
    fd: i32,
    ring: usize,
    ring_size: usize,
    sqes: usize,
    sqes_size: usize,
    sq_off: SqOffsets,
    cq_off: CqOffsets,
    sq_entries: u32,
    sq_mask: u32,
    cq_mask: u32,
    unsubmitted: u32,

    fn none() Uring {
        var u = #zero(Uring);
        u.fd = -1;
        return u;
    }

    fn init() Uring {
        if (builtin.os != .linux) return none(); // io_uring 只有 Linux 有（别的系统上同号的系统调用是别的）
        // BASALT_NO_URING=1：当作起不来，测没有 io_uring 时的做法（macOS、qemu-user、老内核走的那条）：整组测试都能走它
        if (getenv("BASALT_NO_URING") != null) return none();
        var p = #zero(UringParams);
        const fd = syscall(425, 256 as u32, &p) as i32; // io_uring_setup
        if (fd < 0) return none();
        if (p.features & 1 == 0 or p.features & (1 << 8) == 0) { // IORING_FEAT_SINGLE_MMAP、IORING_FEAT_EXT_ARG
            _ = close(fd);
            return none();
        }
        const sq_size = (p.sq_off.array as usize) + (p.sq_entries as usize) * 4;
        const cq_size = (p.cq_off.cqes as usize) + (p.cq_entries as usize) * 16;
        const ring_size = #max(sq_size, cq_size);
        const ring = mmap(null, ring_size, 3, posix.map_shared_populate, fd, 0); // PROT_READ | PROT_WRITE、IORING_OFF_SQ_RING
        if (ring == ~(0 as usize)) { // MAP_FAILED
            _ = close(fd);
            return none();
        }
        const sqes_size = (p.sq_entries as usize) * 64;
        const sqes = mmap(null, sqes_size, 3, posix.map_shared_populate, fd, 0x10000000); // IORING_OFF_SQES
        if (sqes == ~(0 as usize)) {
            _ = munmap(ring, ring_size);
            _ = close(fd);
            return none();
        }
        var u = Uring{
            .fd,
            .ring,
            .ring_size,
            .sqes,
            .sqes_size,
            .sq_off = p.sq_off,
            .cq_off = p.cq_off,
            .sq_entries = p.sq_entries,
            .sq_mask = 0,
            .cq_mask = 0,
            .unsubmitted = 0,
        };
        u.sq_mask = u.word(p.sq_off.ring_mask).*;
        u.cq_mask = u.word(p.cq_off.ring_mask).*;
        return u;
    }

    fn deinit(self: *Uring) void {
        if (self.fd < 0) return;
        _ = munmap(self.sqes, self.sqes_size);
        _ = munmap(self.ring, self.ring_size);
        _ = close(self.fd);
        self.fd = -1;
    }

    fn word(self: *const Uring, off: u32) *u32 {
        return #ptr_from_int(*u32, self.ring + (off as usize));
    }

    // 填一个 SQE（交给内核留到下次 wait 一起）；环满了先交一次。user 是完成时认它用的（EvOp 的地址；取消请求是 0）、
    // flags 放在 rw_flags 那个联合里（accept_flags / msg_flags）
    fn submit(self: *Uring, user: usize, opcode: u8, fd: i32, addr: usize, len: u32, off: u64, flags: u32) void {
        const tail = self.word(self.sq_off.tail).*;
        if (tail -% #atomic_load(self.word(self.sq_off.head), .acquire) >= self.sq_entries) {
            const r = syscall(426, self.fd, self.unsubmitted, 0 as u32, 0 as u32, 0 as usize, 0 as usize); // io_uring_enter
            if (r > 0) self.unsubmitted -= r as u32;
        }
        const idx = tail & self.sq_mask;
        const sqe = #ptr_from_int(*Sqe, self.sqes + (idx as usize) * 64);
        sqe.* = #zero(Sqe);
        sqe.opcode = opcode;
        sqe.fd = fd;
        sqe.addr = addr as u64;
        sqe.len = len;
        sqe.off = off;
        sqe.rw_flags = flags;
        sqe.user_data = user as u64;
        #ptr_from_int(*u32, self.ring + (self.sq_off.array as usize) + (idx as usize) * 4).* = idx;
        #atomic_store(self.word(self.sq_off.tail), tail +% 1, .release);
        self.unsubmitted += 1;
    }

    // 撤掉 user_data 是 target 的那个操作（IORING_OP_ASYNC_CANCEL）：它带着 -ECANCELED 完成；这个请求自己的 user_data 是 0
    fn cancel(self: *Uring, target: usize) void {
        self.submit(0, 14, -1, target, 0, 0, 0);
    }

    // 交上攒着的 SQE、等至少一个完成（最多 timeout 纳秒），完成的操作翻好结果、叫醒等它的
    fn wait(self: *Uring, ev: *Evented, timeout: ?u64) void {
        var ts = KTimespec{ .sec = 0, .nsec = 0 };
        var arg = GetEventsArg{ .sigmask = 0, .sigmask_sz = 8, .pad = 0, .ts = 0 };
        if (timeout) |t| {
            ts.sec = (t / 1000000000) as i64;
            ts.nsec = (t % 1000000000) as i64;
            arg.ts = #int_from_ptr(&ts) as u64;
        }
        const r = syscall(426, self.fd, self.unsubmitted, 1 as u32, (1 | 8) as u32, &arg, 24 as usize); // GETEVENTS | EXT_ARG
        if (r >= 0) {
            self.unsubmitted -= #min(r as u32, self.unsubmitted);
        } else {
            const e = errno();
            if (e != 62 and e != 4 and e != 16) #panic("io.Evented: io_uring_enter failed"); // ETIME、EINTR、EBUSY
        }
        var head = self.word(self.cq_off.head).*;
        const tail = #atomic_load(self.word(self.cq_off.tail), .acquire);
        while (head != tail) : (head +%= 1) {
            const cqe = #ptr_from_int(*Cqe, self.ring + (self.cq_off.cqes as usize) + ((head & self.cq_mask) as usize) * 16);
            if (cqe.user_data == 0) continue; // 取消请求自己的完成（被取消的那个另有一个）
            if (cqe.user_data == wake_mark) { // 别的线程写了 eventfd
                ev.drain_remote();
                continue;
            }
            const e = #ptr_from_int(*EvOp, cqe.user_data as usize);
            e.res = cqe.res;
            ev.in_flight -= 1;
            ev.complete(e);
        }
        #atomic_store(self.word(self.cq_off.head), head, .release);
    }
};

extern fn syscall(n: isize, ...) isize; // long syscall(long, ...)
@link_name("bs_mmap") extern fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize; // 经运行时（64 位的 off_t）；地址当整数：MAP_FAILED 是 -1
extern fn munmap(addr: usize, len: usize) i32;
extern fn close(fd: i32) i32;
extern fn eventfd(initval: u32, flags: i32) i32;
extern fn write(fd: i32, data: *const u64, n: usize) isize;
extern fn read(fd: i32, data: *u64, n: usize) isize;
const PollFd = struct { fd: i32, events: i16, revents: i16 };
extern fn poll(fds: *PollFd, n: usize, timeout: i32) i32; // nfds_t 是 unsigned long

// ---------------------------------------------------------------- 测试

import std.core.diag.testing;

fn add_one(x: u32) u32 {
    return x + 1;
}

fn degraded_work(fs: Io, a: mem.Allocator, ok: *bool) void {
    const path = "basalt-out/evented_no_uring.tmp";
    write_file(fs, path, "降级照样能用") catch return;
    defer blocking().delete(path) catch {};
    const text = read_file(fs, a, path) catch return;
    defer mem.free(a, text);
    const n = run_blocking(fs, add_one, .{41 as u32}); // 交给常驻线程、做完经 eventfd 叫醒循环
    ok.* = text == "降级照样能用" and n == 42;
}

// io_uring 起不来（老内核、禁了它的容器、qemu-user）时不用配置：自动退回常驻线程 + eventfd。本地和 GitHub 的机器都有 io_uring，
// 平常走不到这条路，这里把环换成“没有”（同 io_uring_setup 失败时）跑一遍
test "事件版：没有 io_uring 时自动退回，照样能用" {
    const a = testing.allocator();
    var ev = try Evented.init(a, .{});
    defer ev.deinit();
    if (builtin.os != .windows) {
        ev.ring.deinit();
        ev.ring = Uring.none();
    }
    var ok = false;
    ev.run(degraded_work, .{ ev.io(), a, &ok });
    try #expect(ok);
}
