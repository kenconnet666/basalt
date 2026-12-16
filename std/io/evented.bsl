//*
事件版 Io（std.md 第 3.3 节，自己写，参考 libuv、Zig 0.17 的 std.Io、zio）：一个线程上的事件循环，跑有栈协程（std.core.co.Fiber）
和无栈任务（async fn 的帧）。

    var ev = try io.Evented.init(a, .{});
    // 用完后调用 ev.deinit()，提前返回也要释放。
    ev.run(serve, .{ ev.io(), a });               // serve 跑在一个协程里；它和它起的协程、任务等 IO 时让出给循环

做法：要等的操作都经 submit（fs.bsl 的 Op）。start 开始它（交给系统、挂上计时器、记进 futex 的等待表、交给常驻线程），
等的时候让出——有栈协程停在 co.park 上，无栈任务的帧挂起（await 的 await_suspend 返回 true）；完成时在循环的线程上由 finish
把系统给的结果翻成 op.res，再把等它的放回就绪队列。同一个时刻只有一个在跑，不用锁。事件版私用的那块（EvOp：后端的 OVERLAPPED、
叫醒谁、地址的缓冲）在 Op.sys 里，Op 在协程的栈上或者任务的帧里，等完才离开。
后端（系统给的异步 IO）按目标挑实现（build.md 第 1 节），这里经 ev_ 开头的那组函数用：evented_os.windows.bsl 是 IOCP，
evented_os.posix.bsl 在 Linux 上是 io_uring、别的 POSIX 系统和起不来时都交给常驻线程。后端开始一个操作时说接下来怎么办
（Start：交给系统了、马上有结果、就地做、交给常驻线程），核心照它办；系统做完的经 ev_next 一个个交回来。
没有异步接口的（stat 这些和 run_blocking 经 call、Windows 上本地套接字的连接、不支持 AcceptEx 时的本地 accept）交给几个常驻线程
（第一次用时起、都忙着时再加，最多 4 个），做完记进 remote、经后端叫醒循环（Windows 投完成包、Linux 写 eventfd）。
无栈任务（spawn_task：io.Group / io.future 收 async fn 时用）：一个任务单元记着根帧、取消的标记、正在等的操作；循环恢复它停着的
那个帧，根帧做完时调交来的 done。任务里用同步的写法等（io.read 这些）会卡住整个循环：panic，要 await 能 await 的写法。
边界：run 在 f 返回时返回，还挂着的协程、任务不管（用 Group 等它们做完）；还有没做完的时 deinit 是错（panic）；
所有的都在等、又没有计时器和在飞的 IO 时是死锁（panic）；不在这个循环里调要等的操作时退回阻塞的做法；
循环打开的文件（Windows 上）只能在它的协程、任务里读写；协程的栈默认 256 KB（read_file 在栈上放 64 KB 的缓冲），Windows 上一次提交全部。
还没做：Windows 的计时器是毫秒级的；Windows 的栈按需提交；macOS 的 kqueue 后端（现在都交给常驻线程）。
*//

import std.core.mem;
import std.heap;
import std.core.time;
import std.core.co;
import std.thread.sync;
import std.thread;
import std.core.collections.{Deque, PriorityQueue, List, HashMap};
import .sched;

pub const InitError = error{ system_resources, out_of_memory };

// 计时器、等 futex 的、就绪队列的一项、无栈任务的单元：和模拟共用的调度骨架（sched.bsl）
const Timer = sched.Timer(EvOp);
const Waiter = sched.Waiter(EvOp);
const Ready = sched.Ready(EvOp);
const TaskUnit = sched.Task(EvOp);

// 在等的时候怎么撤（取消时照它）：futex、uncancelable（等子进程、等另一个线程）不响应取消
const WaitKind = enum(u8) { timer, futex, os, uncancelable };

//*
事件版放在 Op.sys 里的一块。后端的那块（OsOp：Windows 的 OVERLAPPED、Linux 的 CQE 结果）在最前面：完成包里的 OVERLAPPED 指针
就是它的地址；Linux 的 user_data 也是它的地址（至少按 8 对齐；1 留给 eventfd 的 READ、0 留给取消请求）
*//
pub const EvOp = struct {
    os: OsOp,
    op: *Op, // 它所在的 Op
    fiber: ?*co.Fiber, // 谁在等：有栈协程，或者无栈任务停着的帧和它的任务单元
    frame: ?*anyopaque,
    task: ?*TaskUnit,
    kind: WaitKind,
    pooled: bool, // 交给了常驻线程：做完时结果已经在 op.res 里
    seq: u64, // 计时器的序号
    aux: usize, // 各操作自己的：accept / connect 新建的套接字、pidfd、线程池的等待句柄
    ev: ?*Evented, // 交给常驻线程的：做完时叫醒哪个循环
    scratch: [32]u64, // 后端各操作的缓冲：AcceptEx 的两个地址、connect 的地址、UDP 的 msghdr / iovec / 对方地址……
};

fn ev_op(op: *Op) *EvOp {
    if (#size_of(EvOp) > #size_of(OpSys)) #compile_error("io.Evented: EvOp doesn't fit in Op.sys");
    return &op.sys as *EvOp;
}

// 后端开始一个操作以后接下来怎么办
pub const Start = enum {
    pending, // 交给系统了：计进在飞的，取消时经 ev_cancel 撤，做完时 ev_next 交回来
    uncancelable, // 交给系统了，不响应取消（等子进程）
    done, // 马上有结果：已经填进 op.res
    here, // 就地阻塞地做（不是循环建的句柄、拿不到扩展函数）
    pool, // 交给常驻线程（没有异步接口的、没有 io_uring 时）
};

// ev_next 交回来的一项：系统做完的一个操作（结果在 EvOp.os 里，finish 翻），或者别的线程叫醒了循环（看 remote）
pub const Completion = union(enum) {
    op: *EvOp,
    notified,
};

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
    dead_timers: HashMap(u64, bool), // 被取消了的计时器（按序号；到期弹出来时丢掉）
    live: usize, // spawn / spawn_task 起的还没做完的
    in_flight: usize, // 等着系统或者常驻线程做完的操作
    seq: u64,
    cur_task: ?*TaskUnit, // 正在跑的任务（循环恢复它的帧时设）
    os: Backend, // 后端：系统给的异步 IO（evented_os.*.bsl）
    // 别的线程叫醒循环：常驻线程做完的、别的线程的 futex_wake 记进这两张表（带锁），再经后端叫醒（ev_notify）
    remote_lock: sync.Mutex,
    remote: List(*EvOp),
    remote_wakes: List(RemoteWake),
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
            .cur_task = null,
            .os = ev_init(a) catch |err| return err,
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
    }

    pub fn deinit(self: *Evented) void {
        if (self.live != 0) #panic("io.Evented.deinit: coroutines or tasks are still running (wait for their group first)");
        self.ready.deinit(self.a);
        self.timers.deinit(self.a);
        self.waiters.deinit(self.a);
        self.dead_timers.deinit(self.a);
        self.remote.deinit(self.a);
        self.remote_wakes.deinit(self.a);
        { // 常驻线程：叫它们退出、等它们做完
            var g = self.pool_lock.lock();
            self.pool_stop = true;
            g.deinit();
        }
        self.pool_sem.release(self.pool_threads.items.len as u32);
        for (self.pool_threads.items) |*t| t.join();
        self.pool_threads.deinit(self.a);
        self.pool_jobs.deinit(self.a);
        ev_deinit(&self.os);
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
            const outer = current_loop;
            current_loop = self;
            _ = ev_arm(&self.os); // 别的线程叫醒循环用的先备好（Linux 的 eventfd 挂进环里：这时 self 的地址不再变）
            self.push_ready(.{ .fiber = main.fiber.?, .frame = null, .task = null });
            self.loop(main.fiber.?);
            if (#return_type(F) == void) {
                current_loop = outer;
                main.deinit();
                return;
            } else {
                const exit_value: ResultOf(F) = main.result();
                current_loop = outer;
                main.deinit();
                return exit_value;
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
        sched.run(EvOp, self.a, r, main, &self.cur_task, &self.live);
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

    // 等系统的完成（最多 timeout 纳秒，空是一直等），完成的操作翻好结果、叫醒等它的；别的线程叫醒的看 remote
    fn wait_os(self: *Evented, timeout: ?u64) void {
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

    pub fn open(self: *Evented, path: []const u8, opts: OpenOptions) FsError!File {
        return ev_open(&self.os, path, opts);
    }

    pub fn close(self: *Evented, f: File) void {
        ev_forget(&self.os, f.handle);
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
        const t = TaskUnit.create(self.a, frame, done, ctx, if (self.on_loop()) self.cur_task else null) catch return error.out_of_memory;
        self.live += 1;
        self.push_ready(.{ .frame, .task = t });
        return t.handle();
    }

    //*
    取消一个协程 / 任务：置上标记；在睡的作废它的计时器、马上叫醒，在等系统的撤掉那个操作（Windows CancelIoEx、
    Linux IORING_OP_ASYNC_CANCEL），完成时它拿到 error.canceled；没在等的，下一个要等的操作直接返回 error.canceled。
    等 futex（Group.wait）、等另一个线程、等子进程的不算
    *//
    pub fn cancel(self: *Evented, unit: *anyopaque) void {
        sched.cancel(EvOp, unit, |e| => self.cancel_wait(e));
    }

    // 撤掉正在等的：在睡的作废计时器、马上叫醒；在等系统的撤掉那个操作
    fn cancel_wait(self: *Evented, e: *EvOp) void {
        if (e.kind == .timer) {
            self.dead_timers.put(self.a, e.seq, true) catch #panic("io.Evented: out of memory");
            e.op.res = .canceled;
            self.wake(e);
        } else if (e.kind == .os) {
            ev_cancel(&self.os, e);
        }
    }

    // 在循环的线程上直接叫；在别的线程上（run_blocking 的函数、别的线程里的 Queue.put……）记进 remote_wakes、请循环的线程去叫
    pub fn futex_wake(self: *Evented, addr: *const u32, all: bool) void {
        if (self.on_loop()) {
            self.futex_wake_local(addr, all);
            return;
        }
        if (ev_armed(&self.os)) { // 叫不醒的（循环还没跑过）：没有在等的
            {
                var g = self.remote_lock.lock();
                self.remote_wakes.push(self.a, .{ .addr, .all }) catch #panic("io.Evented: out of memory");
                g.deinit();
            }
            ev_notify(&self.os);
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

    // 监听、绑定的套接字交给后端（Windows 接到完成端口上），接不上关掉
    pub fn tcp_listen(self: *Evented, addr: Address) NetError!Socket {
        return self.adopt(tcp_listen_sync(addr) catch |err| return err, addr.v6);
    }

    pub fn local_listen(self: *Evented, path: []const u8) NetError!Socket {
        return self.adopt(local_listen_sync(path) catch |err| return err, false);
    }

    pub fn udp_bind(self: *Evented, addr: Address) NetError!Socket {
        return self.adopt(udp_bind_sync(addr) catch |err| return err, addr.v6);
    }

    fn adopt(self: *Evented, s: Socket, v6: bool) NetError!Socket {
        ev_adopt_socket(&self.os, s, v6) catch |e| {
            close_sock(s);
            return e;
        };
        return s;
    }

    pub fn close_socket(self: *Evented, s: Socket) void {
        ev_forget_socket(&self.os, s.handle);
        close_sock(s); // 还在等的操作带着错完成，等它们的照常醒
    }

    // Windows：overlapped 地打开目录、接完成端口；Linux：inotify 的 fd（读的时候交给 io_uring）
    pub fn watch_open(self: *Evented, path: []const u8) FsError!i64 {
        return ev_watch_open(&self.os, path);
    }

    // Windows：父进程这头的管道是 overlapped 的，接到完成端口、记进文件表（像循环打开的文件一样读写）
    pub fn process_spawn(self: *Evented, cmd: *const Command) ProcessError!Child {
        return ev_process_spawn(&self.os, cmd);
    }

    pub fn process_kill(self: *Evented, c: *Child) void {
        _ = self;
        kill_child(c);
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
        return sched.submit(EvOp, e, if (self.on_loop()) self.cur_task else null, |x| => self.start(x), |x| => self.wait_here(x));
    }

    // 在调用的地方等完：在这个循环的有栈协程里让出；在循环跑的任务里是错（会卡住整个循环）；别处阻塞地做
    fn wait_here(self: *Evented, e: *EvOp) void {
        if (sched.park(EvOp, e, self.me(), |x| => self.start(x))) return;
        const op = e.op;
        if (self.on_loop() and self.cur_task != null) #panic("io.Evented: a task running on the event loop waited with a blocking call (it would stall the loop); await the _op version");
        const h: i64 = switch (op.req) {
            .read => |r| r.f.handle,
            .write => |w| w.f.handle,
            else => -1,
        };
        if (h != -1 and ev_owns_file(&self.os, h)) #panic("io.Evented: a file the loop opened was read or written outside its coroutines and tasks");
        op.res = do_blocking(op.req);
    }

    // 一个操作做完了（在循环的线程上）：翻成 op.res，叫醒等它的
    fn complete(self: *Evented, e: *EvOp) void {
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
            else => {},
        }
        switch (self.start_os(e)) {
            .pending => {
                self.in_flight += 1;
                e.kind = .os;
                return true;
            },
            .uncancelable => {
                self.in_flight += 1;
                e.kind = .uncancelable;
                return true;
            },
            .done => return false,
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
            .accept => |l| ev_start_accept(b, e, l, false),
            .local_accept => |l| ev_start_accept(b, e, l, true),
            .connect => |a| ev_start_connect(b, e, a),
            .local_connect => |p| ev_start_local_connect(b, e, p),
            .recv => |r| ev_start_sock(b, e, r.s, #int_from_ptr(r.buf.ptr), r.buf.len, false),
            .send => |x| ev_start_sock(b, e, x.s, #int_from_ptr(x.data.ptr), x.data.len, true),
            .send_to => |x| ev_start_send_to(b, e, x),
            .recv_from => |r| ev_start_recv_from(b, e, r),
            .process_wait => |c| ev_start_process_wait(b, e, c),
        };
    }

    // 系统做完了：后端把 Windows 的状态 / Linux 的 res 翻成 op.res（等它的单元被取消了的，Linux 上报 canceled）
    fn finish(self: *Evented, e: *EvOp) void {
        const op = e.op;
        const b = &self.os;
        const c = self.unit_canceled(e);
        switch (op.req) {
            .sleep, .futex_wait, .call => {},
            .read => |r| op.res = .{ .n = ev_finish_rw(b, e, r.f, r.offset, false, c) },
            .write => |w| op.res = .{ .n = ev_finish_rw(b, e, w.f, w.offset, true, c) },
            .watch_read => op.res = .{ .n = ev_finish_watch(b, e, c) },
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
        {
            var g = self.pool_lock.lock();
            const n = self.pool_threads.items.len;
            if (n < pool_max and self.pool_busy + self.pool_jobs.len() >= n) { // 都忙着：再起一个
                if (thread.spawn(heap.gpa(), .{}, pool_worker, .{self})) |t| {
                    self.pool_threads.push(self.a, t) catch #panic("io.Evented: out of memory");
                } else |_| {}
            }
            if (self.pool_threads.items.len > 0) {
                self.pool_jobs.push_back(self.a, e) catch #panic("io.Evented: out of memory");
                queued = true;
            }
            g.deinit();
        }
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
        {
            var g = self.remote_lock.lock();
            self.remote.push(self.a, e) catch #panic("io.Evented: out of memory");
            g.deinit();
        }
        ev_notify(&self.os);
    }

    // 别的线程叫醒了循环：常驻线程做完的叫醒、别的线程请叫的 futex 叫了
    fn drain_remote(self: *Evented) void {
        var finished: List(*EvOp) = .{};
        var wakes: List(RemoteWake) = .{};
        {
            var g = self.remote_lock.lock();
            finished.append_slice(self.a, self.remote.items) catch #panic("io.Evented: out of memory");
            self.remote.clear();
            wakes.append_slice(self.a, self.remote_wakes.items) catch #panic("io.Evented: out of memory");
            self.remote_wakes.clear();
            g.deinit();
        }
        for (finished.items) |e| { // 放了锁再叫
            self.in_flight -= 1;
            self.complete(e);
        }
        for (wakes.items) |w| self.futex_wake_local(w.addr, w.all);
        wakes.deinit(self.a);
        finished.deinit(self.a);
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

const pool_max: usize = 4;

// 别的线程请循环的线程叫的 futex
const RemoteWake = struct { addr: *const u32, all: bool };

// 常驻线程：等活、阻塞地做、叫醒等它的；deinit 时退出
fn pool_worker(ev: *Evented) void {
    while (true) {
        ev.pool_sem.acquire();
        var job: *EvOp = undefined;
        {
            var g = ev.pool_lock.lock();
            if (ev.pool_stop) { g.deinit(); return; };
            job = ev.pool_jobs.pop_front() orelse { g.deinit(); continue; };
            ev.pool_busy += 1;
            g.deinit();
        }
        job.op.res = do_blocking(job.op.req);
        {
            var g = ev.pool_lock.lock();
            ev.pool_busy -= 1;
            g.deinit();
        }
        ev.wake_from_thread(job); // 之后不再碰 job（在协程的栈上 / 任务的帧里，等它的可能已经接着跑了）
    }
}
