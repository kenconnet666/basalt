//*
事件版 Io（std.md 第 3.3 节，自己写，参考 libuv、Zig 0.17 的 std.Io、zio）：一个线程上的事件循环，跑有栈协程（std.core.co.Fiber）。

    var ev = try io.Evented.init(a, .{});
    // 用完后调用 ev.deinit()，提前返回也要释放。
    ev.run(serve, .{ ev.io(), a });               // serve 跑在一个协程里；它和它起的协程等 IO 时让出给循环

做法：要等的操作都经 submit（fs.bsl 的 Op）。start 开始它（交给系统、挂上计时器、记进 futex 的等待表、交给常驻线程），
等的时候协程停在 co.park 上；完成时在循环的线程上由 finish
把系统给的结果翻成 op.res，再把等它的协程放回就绪队列。同一个时刻只有一个在跑，不用锁。事件版私用的那块（EvOp：后端的 OVERLAPPED、
叫醒谁、地址的缓冲）在 Op.sys 里，Op 在协程的栈上，等完才离开。
后端（系统给的异步 IO）按目标挑实现（build.md 第 1 节），这里经 ev_ 开头的那组函数用：evented_os.windows.bsl 是 IOCP，
evented_os.posix.bsl 在 Linux 上是 io_uring、别的 POSIX 系统和起不来时等就绪（readiness.posix.bsl：kqueue / epoll）。后端开始一个操作时说接下来怎么办
（Start：交给系统了、马上有结果、就地做、交给常驻线程），核心照它办；系统做完的经 ev_next 一个个交回来。
没有异步接口的（stat 这些和 run_blocking 经 call、没有 io_uring 时的普通文件读写、Windows 上本地套接字的连接、不支持 AcceptEx 时的本地 accept）交给几个常驻线程
（第一次用时起、都忙着时再加，最多 4 个），做完记进 remote、经后端叫醒循环（Windows 投完成包、Linux 写 eventfd）。
边界：run 在 f 返回时返回，还挂着的协程不管（用 Group 等它们做完）；还有没做完的时 deinit 是错（panic）；
所有的都在等、又没有计时器和在飞的 IO 时是死锁（panic）；不在这个循环里调要等的操作时退回阻塞的做法；
循环打开的文件（Windows 上）只能在它的协程里读写；协程的栈默认 256 KB（read_file 在栈上放 64 KB 的缓冲），Windows 上按需提交（std.sys.pages）。
*//

import builtin;
import std.core.mem;
import std.core.testing;
import std.core.random.{Random};
import std.heap;
import std.core.time;
import std.core.co;
import std.thread.sync;
import std.thread;
import std.core.collections.{List, Deque, HashMap, PriorityQueue, RawList};
import .sched;
import .serve.{run};
import ..fs.{File, Io, LockKind, Op, OpSys, OpenOptions, failed_res};
import ..net.{Address, Socket};
import ..process.{Child, Command};
import ..fs.{blocking, close_file, do_blocking, lock_os, run_blocking};
import ..net.{close_sock, local_listen_sync, tcp_listen_sync, udp_bind_sync};
import ..process.{kill_child, spawn_child, wait_blocking};

extern fn bs_flush_stdout() void;

// 计时器、等 futex 的、就绪队列的一项：和模拟共用的调度骨架（sched.bsl）
const Timer = sched.Timer(EvOp);
const Waiter = sched.Waiter(EvOp);
const Ready = sched.Ready;

// 在等的时候怎么撤（取消时照它）：futex、uncancelable（等子进程、等另一个线程）不响应取消
const WaitKind = enum(u8) { timer, futex, os, uncancelable };

//*
事件版放在 Op.sys 里的一块。后端的那块（OsOp：Windows 的 OVERLAPPED、Linux 的 CQE 结果）在最前面：完成包里的 OVERLAPPED 指针
就是它的地址；Linux 的 user_data 也是它的地址（至少按 8 对齐；1 留给 eventfd 的 READ、0 留给取消请求）
*//
pub const EvOp = struct {
    os: OsOp,
    op: *Op, // 它所在的 Op
    fiber: ?*co.Fiber, // 谁在等（不在循环的协程里等的是空）
    kind: WaitKind,
    pooled: bool, // 交给了常驻线程：做完时结果已经在 op.res 里
    seq: u64, // 计时器的序号
    limited: bool, // 限时的收：计时器和系统的操作谁先到算谁的
    expired: bool, // 到时间了，操作已经叫系统撤
    aux: usize, // 各操作自己的：accept / connect 新建的套接字、pidfd、线程池的等待句柄
    ev: ?*Evented, // 交给常驻线程的：做完时叫醒哪个循环
    scratch: [32]u64, // 后端各操作的缓冲：AcceptEx 的两个地址、connect 的地址、UDP 的 msghdr / iovec / 对方地址……
};

fn ev_op(op: *Op) *EvOp {
    if (#size_of(EvOp) > #size_of(OpSys)) #compile_error("io.Evented: EvOp doesn't fit in Op.sys");
    return &op.sys as *EvOp;
}

// 交上去就失败了的套接字操作：结果填好，马上返回（两个后端共用）
pub fn failed(e: *EvOp, err: anyerror) Start {
    e.op.res = .{ .sock = err };
    return .done;
}

// 后端开始一个操作以后接下来怎么办
pub const Start = enum {
    pending, // 交给系统了：计进在飞的，取消时经 ev_cancel 撤，做完时 ev_next 交回来
    uncancelable, // 交给系统了，不响应取消（等子进程）
    done, // 马上有结果：已经填进 op.res
    ready, // 马上做完了：系统给的结果在 EvOp.os 里，照常翻（finish）
    here, // 就地阻塞地做（不是循环建的句柄、拿不到扩展函数）
    pool, // 交给常驻线程（没有异步接口的、没有 io_uring 时）
};

// ev_next 交回来的一项：系统做完的一个操作（结果在 EvOp.os 里，finish 翻），或者别的线程叫醒了循环（看 remote）
pub const Completion = union(enum) {
    op: *EvOp,
    notified,
};

// 正在跑的循环（run 里设）：它的方法只在它自己的协程里让出
threadlocal var current_loop: ?*Evented = null;

// 当前线程上的 Io：在一个事件版循环的 run 里（它的协程里）是那个循环，别处是阻塞版（给 C 的钩子 bs_io_current）
pub fn current() Io {
    return looping() ?? blocking();
}

/// 当前线程正跑着的事件循环（io.SimIo 的 run 里是模拟的那个）；不在循环里是 null
pub fn looping() ?Io {
    if (current_loop) |ev| return ev.io();
    if (running_sim()) |s| return s.io();
    return null;
}

pub const Evented = struct {
    a: mem.Allocator,
    stack_size: usize,
    wake_from_threads: bool,
    ready: Deque(Ready),
    timers: PriorityQueue(Timer),
    waiters: RawList(Waiter),
    dead_timers: HashMap(u64, bool), // 被取消了的计时器（按序号；到期弹出来时丢掉）
    live: usize, // spawn 起的还没做完的
    in_flight: usize, // 等着系统或者常驻线程做完的操作
    seq: u64,
    os: Backend, // 后端：系统给的异步 IO（evented_os.*.bsl）
    // 别的线程叫醒循环：常驻线程做完的、别的线程的 futex_wake 记进这两张表（带锁），再经后端叫醒（ev_notify）
    remote_lock: sync.Mutex,
    remote: RawList(*EvOp),
    remote_wakes: RawList(RemoteWake),
    // 常驻线程：从 pool_jobs 里取活（第一次用时起，忙不过来时再加，最多 pool_max 个）
    pool_max: usize,
    pool_lock: sync.Mutex,
    pool_jobs: Deque(*EvOp),
    pool_sem: sync.Semaphore,
    pool_threads: RawList(thread.Thread(void)),
    pool_busy: u32,
    pool_stop: bool,

    pub const Options = struct {
        stack_size: usize = co.roomy_stack, // spawn 起的协程的栈（用到的页才占内存）
        // 别的线程（不是 run_blocking 交出去的）会 futex_wake 这个循环里等着的时设上：所有的都在等时不当成死锁，等别的线程来叫
        wake_from_threads: bool = false,
        // 常驻线程最多几个（run_blocking、起进程、没有异步接口的那些在上面做；用到才起）；0 照核数，4 到 32 个
        blocking_threads: u32 = 0,
    };

    pub fn init(a: mem.Allocator, opts: Options) !Evented {
        return Evented{
            .a,
            .stack_size = opts.stack_size,
            .wake_from_threads = opts.wake_from_threads,
            .ready = .{},
            .timers = PriorityQueue(Timer).init(Timer.less),
            .waiters = .{},
            .dead_timers = .{},
            .live = 0,
            .in_flight = 0,
            .seq = 0,
            .os = try ev_init(a),
            .remote_lock = .{},
            .remote = .{},
            .remote_wakes = .{},
            .pool_lock = .{},
            .pool_jobs = .{},
            .pool_sem = .{},
            .pool_threads = .{},
            .pool_max = if (opts.blocking_threads != 0) opts.blocking_threads as usize
                else thread.cpu_count().clamp(4, 32),
            .pool_busy = 0,
            .pool_stop = false,
        };
    }

    pub fn deinit(self: *Evented) void {
        if (self.live != 0) #panic("io.Evented.deinit: coroutines are still running (wait for their group first)");
        self.ready.deinit(self.a);
        self.timers.deinit(self.a);
        self.waiters.deinit(self.a);
        self.dead_timers.deinit(self.a);
        self.remote.deinit(self.a);
        self.remote_wakes.deinit(self.a);
        // 常驻线程：叫它们退出、等它们做完
        var g = self.pool_lock.lock();
        self.pool_stop = true;
        g.deinit();
        self.pool_sem.release(self.pool_threads.items.len as u32);
        for *t in self.pool_threads.items { t.join(); }
        self.pool_threads.deinit(self.a);
        self.pool_jobs.deinit(self.a);
        ev_deinit(&self.os);
    }

    pub fn io(self: *Evented) Io {
        return self as Io;
    }

    // 在一个协程（1 MB 的栈）里跑 f(args…) 到它返回：期间它和它起的协程等 IO 时让出给循环；返回 f 的返回值
    pub fn run(self: *Evented, f: $F, @like(F) args: $A = .{}) #return_type(F) {
        var main = co.spawn(.{ .stack_size = #max(co.roomy_stack, 1024 * 1024) }, f, args) catch mem.out_of_memory();
        defer main.deinit();
        const outer = current_loop;
        current_loop = self;
        defer current_loop = outer;
        const locks = sync.enter_loop();
        defer sync.leave_loop(locks);
        _ = ev_arm(&self.os); // 别的线程叫醒循环用的先备好（Linux 的 eventfd 挂进环里：这时 self 的地址不再变）
        self.push_ready(.{ .fiber = main.fiber.! });
        self.loop(main.fiber.!);
        if (#return_type(F) == void) {
            return;
        } else {
            return main.result();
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
                self.timers.pop();
                if (self.dead_timers.remove(t.seq) != null) continue; // 被取消时已经叫醒了（可能都做完了）
                if (t.op.kind == .os) { // 限时的收到时间了：撤掉，系统交回来时报 timed_out
                    t.op.expired = true;
                    ev_cancel(&self.os, t.op);
                    continue;
                }
                if (t.op.kind == .futex) { // 限时等的到时间了：不等了
                    _ = sched.stop_waiting(EvOp, &self.waiters, t.op);
                    t.op.expired = true;
                }
                self.complete(t.op);
            }
        }
    }

    // 跑就绪队列里的一项：恢复它（做完了收掉）
    fn run_ready(self: *Evented, r: Ready, main: *co.Fiber) void {
        sched.run(r, main, &self.live);
    }

    fn push_ready(self: *Evented, r: Ready) void {
        self.ready.push_back(self.a, r);
    }

    fn on_loop(self: *Evented) bool {
        const cur = current_loop ?? return false;
        return cur == self;
    }

    // 在这个循环的协程里时是当前协程；不在是空
    fn me(self: *Evented) ?*co.Fiber {
        if (!self.on_loop()) return null;
        return co.current();
    }

    // 等系统的完成（最多 timeout 纳秒，空是一直等），完成的操作翻好结果、叫醒等它的；别的线程叫醒的看 remote
    fn wait_os(self: *Evented, timeout: ?u64) void {
        if (builtin.os != .windows and timeout != 0) bs_flush_stdout(); // 要歇下来了：攒着的日志先让人看见（Windows 有线程替它写）
        ev_wait(&self.os, timeout);
        while (ev_next(&self.os)) |c| {
            switch (c) {
                .op => |e| {
                    self.in_flight -= 1;
                    self.complete(e);
                },
                .notified => self.drain_remote(),
            }
        }
    }

    // ---------------------------------------------------------------- 不用等的 Io 方法

    pub fn open(self: *Evented, path: []const u8, opts: OpenOptions) !File {
        return ev_open(&self.os, path, opts);
    }

    pub fn close(self: *Evented, f: File) void {
        ev_forget(&self.os, f.handle);
        close_file(f);
    }

    // 等别人放文件锁，不占常驻线程：以前一个等着的占一个，请求一多就把它们占满，拿着锁的那个要落盘、改名时排不上队，谁也
    // 走不了（2026-12-30 写待办服务撞到的）。Windows 的锁本来就能异步地等；别的系统没有这样的接口，隔一会儿试一次（1 毫秒
    // 起、翻倍到 16 毫秒）。取消了的给 error.canceled
    pub fn lock_file(self: *Evented, f: File, kind: LockKind, wait: bool) !bool {
        if (try lock_os(f, kind, false)) return true;
        if (!wait) return false;
        if (ev_waits_for_lock and ev_owns_file(&self.os, f.handle)) {
            _ = try self.io().perform(.{ .lock = .{ .f, .kind } }).n;
            return true;
        }
        var pause = time.Duration.from_ms(1);
        while (true) {
            try self.io().sleep(pause);
            if (try lock_os(f, kind, false)) return true;
            pause = .from_ns(#min(pause.ns * 2, 16_000_000));
        }
    }

    // 一个有栈协程（放进就绪队列，循环接着跑它）；句柄就是它（做完以前有效）
    pub fn spawn(self: *Evented, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) !?*anyopaque {
        const f = co.spawn_raw(.{ .stack_size = self.stack_size }, start, ctx) catch return error.out_of_memory;
        self.live += 1;
        self.push_ready(.{ .fiber = f });
        return f;
    }

    //*
    取消一个协程：置上标记；在睡的作废它的计时器、马上叫醒，在等系统的撤掉那个操作（Windows CancelIoEx、
    Linux IORING_OP_ASYNC_CANCEL），完成时它拿到 error.canceled；没在等的，下一个要等的操作直接返回 error.canceled。
    等队列（Queue.get / put）的也醒，get 给 null、put 给 error.canceled；等子进程的（Child.wait）把子进程结束掉。
    等锁、Group.wait、另一个线程的不算
    *//
    pub fn cancel(self: *Evented, unit: *anyopaque) void {
        sched.cancel(EvOp, unit, |e| => self.cancel_wait(e));
    }

    // 撤掉正在等的：在睡的作废计时器、马上叫醒；在等系统的撤掉那个操作
    fn cancel_wait(self: *Evented, e: *EvOp) void {
        if (e.op.req is .process_wait c) {
            kill_child(c); // 没人要它的结果了：结束它（连它起的），等着的马上就醒（句柄还没收，号不会给了别人）
        } else if (e.kind == .timer) {
            self.dead_timers.put(self.a, e.seq, true);
            e.op.res = .canceled;
            self.wake(e);
        } else if (e.kind == .os) {
            ev_cancel(&self.os, e);
        } else if (e.kind == .futex and sched.give_up(EvOp, &self.waiters, e)) self.complete(e);
    }

    // 在循环的线程上直接叫；在别的线程上（run_blocking 的函数、别的线程里的 Queue.put……）记进 remote_wakes、请循环的线程去叫
    pub fn futex_wake(self: *Evented, addr: *const u32, all: bool) void {
        if (self.on_loop()) {
            self.futex_wake_local(addr, all);
            return;
        }
        if (ev_armed(&self.os)) { // 叫不醒的（循环还没跑过）：没有在等的
            var g = self.remote_lock.lock();
            self.remote_wakes.push(self.a, .{ .addr, .all });
            g.deinit();
            ev_notify(&self.os);
        }
        sync.futex_wake(addr, all); // 不在循环里等的（退回阻塞的做法）
    }

    fn futex_wake_local(self: *Evented, addr: *const u32, all: bool) void {
        sched.wake_waiters(EvOp, &self.waiters, addr, all, |op| => self.complete(op));
    }

    // 监听、绑定的套接字交给后端（Windows 接到完成端口上），接不上关掉
    pub fn tcp_listen(self: *Evented, addr: Address) !Socket {
        return self.adopt(try tcp_listen_sync(addr), addr.v6);
    }

    pub fn local_listen(self: *Evented, path: []const u8) !Socket {
        return self.adopt(try local_listen_sync(path), false);
    }

    pub fn udp_bind(self: *Evented, addr: Address) !Socket {
        return self.adopt(try udp_bind_sync(addr), addr.v6);
    }

    pub fn udp_bind_shared(self: *Evented, addr: Address) !Socket {
        return self.adopt(try udp_bind_sync(addr, true), addr.v6);
    }

    fn adopt(self: *Evented, s: Socket, v6: bool) !Socket {
        errdefer close_sock(s);
        try ev_adopt_socket(&self.os, s, v6);
        return s;
    }

    pub fn close_socket(self: *Evented, s: Socket) void {
        ev_forget_socket(&self.os, s.handle);
        close_sock(s); // 还在等的操作带着错完成，等它们的照常醒
    }

    // Windows：overlapped 地打开目录、接完成端口；Linux：inotify 的 fd（读的时候交给 io_uring）
    pub fn watch_open(self: *Evented, path: []const u8) !i64 {
        return ev_watch_open(&self.os, path);
    }

    // Windows 上交给常驻线程起：起一个要几毫秒到几十毫秒（杀毒软件还要看一眼 exe），在这个线程上起的话别的协程都停着，
    // 几十个一起起也只能一个一个来（2026-12-29 量的：32 个协程起 200 个 cmd，4.6 秒 → 0.96 秒）。别的系统零点几毫秒，就地起。
    // Windows 上父进程这头的管道是 overlapped 的，接到完成端口、记进文件表（像循环打开的文件一样读写）
    pub fn process_spawn(self: *Evented, cmd: *const Command) !Child {
        var given = cmd.*;
        // 接到文件上的：循环打开的文件，孩子不一定能照普通的读写（Windows），换一个给它
        var lent: [3]?File = .{ null, null, null };
        defer for f in lent { if (f) |x| close_file(x); }
        if (given.stdin is .file f) if (try ev_lend(&self.os, f, true)) |x| {
            lent[0] = x;
            given.stdin = .{ .file = x };
        };
        if (given.stdout is .file f) if (try ev_lend(&self.os, f, false)) |x| {
            lent[1] = x;
            given.stdout = .{ .file = x };
        };
        if (given.stderr is .file f) if (try ev_lend(&self.os, f, false)) |x| {
            lent[2] = x;
            given.stderr = .{ .file = x };
        };
        var c = if (ev_slow_spawn) try run_blocking(self.io(), spawn_child, .{ &given, true })
            else try spawn_child(&given, true);
        ev_adopt_child(&self.os, &c) catch |e| {
            kill_child(&c);
            _ = wait_blocking(&c);
            return e;
        };
        return c;
    }

    pub fn process_kill(self: *Evented, c: *Child) void {
        _ = self;
        kill_child(c);
    }

    // ---------------------------------------------------------------- 等的操作

    // 见 fs.bsl 的 Op：在调用的地方等完——在这个循环的协程里让出；别处阻塞地做
    pub fn submit(self: *Evented, op: *Op) void {
        const e = ev_op(op);
        e.op = op;
        e.fiber = null;
        e.pooled = false;
        e.limited = false;
        e.expired = false;
        if (sched.park(EvOp, e, self.me(), |x| => self.start(x))) return;
        // 这个协程跑在别的循环上：在这儿等的话那边整个停住，等锁、等队列的更是没人来叫醒（2026-12-30：测试里拿没跑起来的循环
        // 建了东西，交给另一个循环上的服务用，一直挂着什么都不说）
        if (builtin.mode == .debug) if (current_loop) |here| if (here != self)
            #panic("io.Evented: this Io belongs to another event loop than the one this coroutine runs on, so waiting here would stop them all: use the one it runs on ('io.current()', 'req.fs')");
        const h: i64 = switch (op.req) {
            .read => |r| r.f.handle,
            .write => |w| w.f.handle,
            else => -1,
        };
        if (h != -1 and ev_owns_file(&self.os, h))
            #panic("io.Evented: a file the loop opened was read or written outside its coroutines");
        op.res = do_blocking(op.req);
    }

    fn limit(self: *Evented, e: *EvOp, d: time.Duration) void {
        self.seq += 1;
        e.seq = self.seq;
        e.limited = true;
        self.timers.push(self.a, .{ .deadline = time.Instant.now().ns +| d.ns, .seq = e.seq, .op = e });
    }

    // 限时的收先做完了：它的计时器作废。堆顶作废了的顺手拿掉（一次次限时地收时不攒着）
    fn drop_limit(self: *Evented, e: *EvOp) void {
        self.dead_timers.put(self.a, e.seq, true);
        while (self.timers.peek()) |t| {
            if (self.dead_timers.remove(t.seq) == null) break;
            self.timers.pop();
        }
    }

    // 一个操作做完了（在循环的线程上）：翻成 op.res，叫醒等它的
    fn complete(self: *Evented, e: *EvOp) void {
        if (e.limited and !e.expired) self.drop_limit(e);
        if (e.pooled) ev_after_pool(&self.os, e) else self.finish(e);
        self.wake(e);
    }

    fn wake(self: *Evented, e: *EvOp) void {
        self.push_ready(sched.woken(EvOp, e));
    }

    // 等它的所在的单元被取消了没有
    fn unit_canceled(self: *Evented, e: *const EvOp) bool {
        _ = self;
        if (e.fiber) |f| return f.canceled;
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
                self.timers.push(self.a, .{ .deadline = time.Instant.now().ns + d.ns, .seq = e.seq, .op = e });
                op.res = .done;
                return true;
            },
            .futex_wait => |w| {
                op.res = .done;
                if (#atomic_load(w.addr, .acquire) != w.expect) return false;
                e.kind = .futex;
                self.waiters.push(self.a, .{ .addr = w.addr, .op = e });
                if (w.within) |d| self.limit(e, d);
                return true;
            },
            else => {},
        }
        switch (self.start_os(e)) {
            .pending => {
                self.in_flight += 1;
                e.kind = .os;
                const within: ?time.Duration = switch (op.req) {
                    .recv, .recv_from => |r| r.within,
                    .send => |x| x.within,
                    .connect => |x| x.within,
                    .watch_read => |x| x.within,
                    else => null,
                };
                if (within) |d| self.limit(e, d);
                return true;
            },
            .uncancelable => {
                self.in_flight += 1;
                e.kind = .uncancelable;
                return true;
            },
            .done => return false,
            .ready => {
                self.finish(e);
                return false;
            },
            .here => {
                op.res = do_blocking(op.req);
                return false;
            },
            .pool => return self.to_pool(e),
        }
    }

    // 交给后端开始（没有异步接口的 call 直接交给常驻线程）
    fn start_os(self: *Evented, e: *EvOp) Start {
        const b = &self.os;
        return switch (e.op.req) {
            .sleep, .futex_wait => unreachable,
            .call => .pool,
            .read => |r| ev_start_rw(b, e, r.f, #int_from_ptr(r.buf.ptr), r.buf.len, r.offset, false),
            .write => |w| ev_start_rw(b, e, w.f, #int_from_ptr(w.data.ptr), w.data.len, w.offset, true),
            .watch_read => |w| ev_start_watch(b, e, w),
            .lock => |l| ev_start_lock(b, e, l),
            .accept => |l| ev_start_accept(b, e, l, false),
            .local_accept => |l| ev_start_accept(b, e, l, true),
            .connect => |x| ev_start_connect(b, e, x.to),
            .local_connect => |p| ev_start_local_connect(b, e, p),
            .recv => |r| ev_start_sock(b, e, r.s, #int_from_ptr(r.buf.ptr), r.buf.len, false),
            .send => |x| ev_start_sock(b, e, x.s, #int_from_ptr(x.data.ptr), x.data.len, true),
            .send_to => |x| ev_start_send_to(b, e, x),
            .recv_from => |r| ev_start_recv_from(b, e, r),
            .process_wait => |c| {
                if (self.unit_canceled(e)) kill_child(c); // 等以前就取消了：同 cancel_wait
                if (c.enter()) |code| {
                    e.op.res = .{ .exit = code };
                    return .done;
                }
                const how = ev_start_process_wait(b, e, c);
                if (how == .here or how == .pool) _ = c.leave(false); // 阻塞地等的那边自己会记
                return how;
            },
        };
    }

    // 系统做完了：后端把 Windows 的状态 / Linux 的 res 翻成 op.res（等它的单元被取消了的，Linux 上报 canceled）
    fn finish(self: *Evented, e: *EvOp) void {
        const op = e.op;
        const b = &self.os;
        const unit = self.unit_canceled(e);
        const c = unit or e.expired; // 取消了、到时间撤掉的
        switch (op.req) {
            .sleep, .futex_wait, .call => {},
            .read => |r| op.res = .{ .n = ev_finish_rw(b, e, r.f, r.offset, false, c) },
            .write => |w| op.res = .{ .n = ev_finish_rw(b, e, w.f, w.offset, true, c) },
            .watch_read => op.res = .{ .n = ev_finish_watch(b, e, c) },
            .lock => op.res = .{ .n = ev_finish_lock(b, e) },
            .accept => |l| op.res = .{ .sock = ev_finish_accept(b, e, l, false, c) },
            .local_accept => |l| op.res = .{ .sock = ev_finish_accept(b, e, l, true, c) },
            .connect => op.res = .{ .sock = ev_finish_connect(b, e, true, c) },
            .local_connect => op.res = .{ .sock = ev_finish_connect(b, e, false, c) },
            .recv => |r| op.res = .{ .sent = ev_finish_sock(b, e, r.s, c) },
            .send => |x| op.res = .{ .sent = ev_finish_sock(b, e, x.s, c) },
            .send_to => |x| op.res = .{ .sent = ev_finish_sock(b, e, x.s, c) },
            .recv_from => |r| op.res = .{ .dgram = ev_finish_recv_from(b, e, r.s, c) },
            .process_wait => |x| op.res = .{ .exit = ev_finish_process_wait(b, e, x) },
        }
        if (e.expired and !unit and op.res.failure() == error.canceled) op.res = failed_res(op.req, error.timed_out);
    }

    // ---------------------------------------------------------------- 交给常驻线程

    //*
    交给常驻线程阻塞地做（call 跑它的函数，别的照 do_blocking），等的这边让出；做完记进 remote、经后端叫醒循环。
    常驻线程第一次用时起，都忙着时再加，最多 pool_max 个；后端叫不醒循环（Linux 建不了 eventfd）、一个线程都起不了时就地做
    *//
    fn to_pool(self: *Evented, e: *EvOp) bool {
        if (!ev_arm(&self.os)) {
            e.op.res = do_blocking(e.op.req);
            return false;
        }
        e.ev = self;
        e.pooled = true;
        var queued = false;
        var g = self.pool_lock.lock();
        const n = self.pool_threads.items.len;
        if (n < self.pool_max and self.pool_busy + self.pool_jobs.len() >= n) { // 都忙着：再起一个
            if (thread.spawn(heap.gpa(), .{}, pool_worker, .{self})) |t| {
                self.pool_threads.push(self.a, t);
            } else |_| {}
        }
        if (self.pool_threads.items.len > 0) {
            self.pool_jobs.push_back(self.a, e);
            queued = true;
        }
        g.deinit();
        if (!queued) {
            e.pooled = false;
            e.op.res = do_blocking(e.op.req);
            return false;
        }
        e.kind = .uncancelable;
        self.in_flight += 1;
        self.pool_sem.release(1);
        return true;
    }

    // 从别的线程叫醒循环里等着的（它已经计进 in_flight）：记进 remote、经后端叫醒循环。叫完就不能再碰 e（等它的可能已经接着跑了）
    fn wake_from_thread(self: *Evented, e: *EvOp) void {
        var g = self.remote_lock.lock();
        self.remote.push(self.a, e);
        g.deinit();
        ev_notify(&self.os);
    }

    // 别的线程叫醒了循环：常驻线程做完的叫醒、别的线程请叫的 futex 叫了
    fn drain_remote(self: *Evented) void {
        var finished = List(*EvOp).init(self.a);
        var wakes = List(RemoteWake).init(self.a);
        var g = self.remote_lock.lock();
        finished.append_slice(self.remote.items);
        self.remote.clear();
        wakes.append_slice(self.remote_wakes.items);
        self.remote_wakes.clear();
        g.deinit();
        for e in finished.items { // 放了锁再叫
            self.in_flight -= 1;
            self.complete(e);
        }
        for w in wakes.items { self.futex_wake_local(w.addr, w.all); }
        wakes.deinit();
        finished.deinit();
    }
};

// 别的线程请循环的线程叫的 futex
const RemoteWake = struct { addr: *const u32, all: bool };

// 常驻线程：等活、阻塞地做、叫醒等它的；deinit 时退出
fn pool_worker(ev: *Evented) void {
    while (true) {
        ev.pool_sem.acquire();
        var job: *EvOp = undefined;
        var take_guard = ev.pool_lock.lock();
        if (ev.pool_stop) { take_guard.deinit(); return; };
        job = ev.pool_jobs.pop_front() ?? { take_guard.deinit(); continue; };
        ev.pool_busy += 1;
        take_guard.deinit();
        job.op.res = do_blocking(job.op.req);
        var done_guard = ev.pool_lock.lock();
        ev.pool_busy -= 1;
        done_guard.deinit();
        ev.wake_from_thread(job); // 之后不再碰 job（在协程的栈上，等它的可能已经接着跑了）
    }
}

// 睡长短不一的觉，记下有没有醒早了的
fn nap(io: Io, seed: u64, early: *u32) void {
    var r = Random.init(seed);
    for _ in [0..8) {
        const d = time.Duration.from_us(r.range(u64, 200, 6000));
        const began = time.Instant.now();
        io.sleep(d) catch {};
        if (began.elapsed() < d) early.* += 1;
    }
}

test "睡觉：几十个协程一起睡，旁边的线程不停叫醒循环，没有一个醒早了的、漏掉的" {
    const early = try run(|io| => {
        var early: u32 = 0;
        var g = Group.init(io, testing.allocator());
        defer g.deinit();
        for i in [0 as u64 .. 40) { try g.spawn(nap, .{ io, i, &early }); }
        for _ in [0..30) { run_blocking(io, || => thread.sleep(.from_us(300))); }
        g.wait();
        return early;
    });
    try #expect(early == 0);
}

@tag(.slow)
test "睡得准：一毫秒就是一毫秒上下，不是系统的一格（Windows 是 15.6 毫秒）" {
    try run(|io| => {
        const began = time.Instant.now();
        for _ in [0..50) { try io.sleep(.from_ms(1)); }
        try #expect(began.elapsed() < time.Duration.from_ms(250));
        const far = time.Instant.now();
        try io.sleep(.from_ms(130)); // 先粗粗地等，快到了才上闹钟
        try #expect(far.elapsed() >= time.Duration.from_ms(130) and far.elapsed() < time.Duration.from_ms(140));
    });
    const began = time.Instant.now();
    for _ in [0..50) { try blocking().sleep(.from_ms(1)); }
    try #expect(began.elapsed() < time.Duration.from_ms(250));
}
