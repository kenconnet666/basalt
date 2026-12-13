//*
确定性模拟的 Io（std.md 第 3.3 节，第十五批；做法自己定的，思路同 FoundationDB 的模拟、TigerBeetle 的 VOPR、Tokio 的 turmoil）：

    var sim = io.SimIo.init(a, .{ .seed = 7 });
    defer sim.deinit();
    sim.inject(.{ .op = .write, .path = "log", .after = 2, .err = error.no_space });
    try sim.run(serve, .{ sim.io(), a });

和 io.Evented 一样在一个线程上跑有栈协程和无栈任务（同样的代码两边都能跑），不同的是：
- 时间是虚拟的：sleep 挂一个计时器，所有的都在等时时钟直接跳到最早到期的那个（睡一小时也是一下）；run 里 time.Instant.now() 读虚拟的时钟，
  所以看时间的测试（谁先到、等超时、用了多久）在这里跑得快、结果每次一样，能进 CI；
- 就绪的先后：.seed 是 0 时先来先跑，不是 0 时按种子随机挑（换几个种子跑，找依赖先后的错；同一个种子每次一样）；
- 能注入故障（inject）：匹配的文件操作前 after 次照常，之后 times 次（0 是一直）返回给的错误。
文件还是真的文件（在这个线程上阻塞地读写：没有别的线程，先后照样确定）；run_blocking 交来的就地跑；子进程照阻塞版。
还没有：网络（连接、收发返回 net_failed）、文件监视（access_denied）；别的线程 futex_wake 叫不醒这里等着的。
边界同事件版：run 在 f 返回时返回，还挂着的协程、任务不管；还有没做完的时 deinit 是错；所有的都在等、又没有计时器时是死锁（panic）。
*//

import std.core.mem;
import std.core.math.time;
import std.core.concurrent.co;
import std.core.concurrent.sync;
import std.core.collections.{List, PriorityQueue, HashMap};

// 在这个线程上跑着的模拟（io.current() 给它）
threadlocal var running: ?*SimIo = null;

pub fn running_sim() ?*SimIo {
    return running;
}

const Timer = struct { deadline: u64, seq: u64, op: *SimOp };

fn timer_less(a: *const Timer, b: *const Timer) bool {
    if (a.deadline != b.deadline) return a.deadline < b.deadline;
    return a.seq < b.seq;
}

const Waiter = struct { addr: *const u32, op: *SimOp };

const SimReady = struct { fiber: ?*co.Fiber, frame: ?*anyopaque, task: ?*SimTask };

// 交给模拟跑的一个无栈任务（同事件版的 TaskUnit：取消时连子任务一起）
const SimTask = struct {
    root: *anyopaque,
    canceled: bool,
    wait: ?*SimOp,
    done: *fn (?*anyopaque) void,
    ctx: ?*anyopaque,
    parent: ?*SimTask,
    first_child: ?*SimTask,
    prev: ?*SimTask,
    next: ?*SimTask,
};

// 放在 Op.sys 里的一块：谁在等、在等什么（取消时照它撤）
const SimOp = struct {
    op: *Op,
    fiber: ?*co.Fiber,
    frame: ?*anyopaque,
    task: ?*SimTask,
    timer: bool, // 在睡：取消时作废计时器、马上叫醒
    seq: u64,
};

fn sim_op(op: *Op) *SimOp {
    if (#size_of(SimOp) > #size_of(OpSys)) #compile_error("io.SimIo: SimOp doesn't fit in Op.sys");
    return &op.sys as *SimOp;
}

// 注入的故障匹配哪种操作
pub const FaultOp = enum { open, read, write, any };

pub const Fault = struct {
    op: FaultOp,
    path: []const u8 = "", // 路径里有这一段的（空是哪个都算；切片要活得比模拟久）
    after: u32 = 0, // 前几次照常
    times: u32 = 1, // 之后失败几次（0 是一直失败）
    err: FsError,
    seen: u32 = 0, // 匹配过几次（内部）
};

pub const SimIo = struct {
    a: mem.Allocator,
    stack_size: usize,
    seed: u64,
    rng: u64,
    now_ns: u64, // 虚拟的时钟
    ready: List(SimReady),
    timers: PriorityQueue(Timer),
    waiters: List(Waiter),
    dead_timers: HashMap(u64, bool), // 被取消了的计时器（按序号）
    faults: List(Fault),
    paths: HashMap(i64, []u8), // 打开的文件 → 路径（按路径匹配故障）
    live: usize, // spawn / spawn_task 起的还没做完的
    seq: u64,
    cur_task: ?*SimTask,
    steps: u64, // 跑了几步（恢复了几次协程、任务）

    pub const Options = struct {
        seed: u64 = 0, // 0：就绪的先来先跑；别的：按种子随机挑
        stack_size: usize = 256 * 1024, // spawn 起的协程的栈
        start_ns: u64 = 1_000_000_000, // 虚拟的时钟从哪开始
    };

    pub fn init(a: mem.Allocator, opts: Options) SimIo {
        return .{
            .a,
            .stack_size = opts.stack_size,
            .seed = opts.seed,
            .rng = opts.seed,
            .now_ns = opts.start_ns,
            .ready = .{},
            .timers = PriorityQueue(Timer).init(timer_less),
            .waiters = .{},
            .dead_timers = .{},
            .faults = .{},
            .paths = .{},
            .live = 0,
            .seq = 0,
            .cur_task = null,
            .steps = 0,
        };
    }

    pub fn deinit(self: *SimIo) void {
        if (self.live != 0) #panic("io.SimIo.deinit: coroutines or tasks are still running (wait for their group first)");
        self.ready.deinit(self.a);
        self.timers.deinit(self.a);
        self.waiters.deinit(self.a);
        self.dead_timers.deinit(self.a);
        self.faults.deinit(self.a);
        var it = self.paths.iter();
        while (it.next()) |e| mem.free(self.a, e.value);
        self.paths.deinit(self.a);
    }

    pub fn io(self: *SimIo) Io {
        return self as Io;
    }

    // 虚拟的现在
    pub fn now(self: *const SimIo) time.Instant {
        return .{ .ns = self.now_ns };
    }

    // 加一条故障（按加的先后匹配）
    pub fn inject(self: *SimIo, f: Fault) void {
        self.faults.push(self.a, f) catch #panic("io.SimIo: out of memory");
    }

    // 在一个协程里跑 f(args…) 到它返回（同 Evented.run；async fn 当任务跑）；期间 time.Instant.now() 读虚拟的时钟
    pub fn run(self: *SimIo, f: $F, args: $A) ResultOf(F) {
        if (comptime co.is_task(#return_type(F))) {
            if (ResultOf(F) == void) {
                self.run(SimTaskMain(F, A).main, .{ self.io(), self.a, f, args });
            } else {
                return self.run(SimTaskMain(F, A).main, .{ self.io(), self.a, f, args });
            }
        } else {
            var main = co.spawn(.{ .stack_size = 1024 * 1024 }, f, args) catch #panic("io.SimIo.run: out of memory for the main coroutine");
            defer main.deinit();
            const outer = running;
            running = self;
            defer running = outer;
            const clock = time.virtual_clock;
            time.virtual_clock = &self.now_ns;
            defer time.virtual_clock = clock;
            self.push_ready(.{ .fiber = main.fiber.?, .frame = null, .task = null });
            self.loop(main.fiber.?);
            if (#return_type(F) == void) {
                return;
            } else {
                return main.result();
            }
        }
    }

    // 跑就绪的；都在等时时钟跳到最早的计时器、叫醒同一时刻到期的
    fn loop(self: *SimIo, main: *co.Fiber) void {
        while (!main.is_done()) {
            while (self.ready.items.len > 0) {
                const r = self.next_ready();
                self.run_ready(r, main);
            }
            if (main.is_done()) return;
            const first = self.timers.peek() orelse #panic("io.SimIo: everything is waiting and no timer can wake it (a deadlock)");
            if (first.deadline > self.now_ns) self.now_ns = first.deadline;
            while (self.timers.peek()) |t| {
                if (t.deadline > self.now_ns) break;
                _ = self.timers.pop();
                if (self.dead_timers.remove(t.seq) != null) continue; // 被取消时已经叫醒了
                self.wake(t.op);
            }
        }
    }

    // 下一个跑谁：先来先跑，或者按种子随机挑（splitmix64）
    fn next_ready(self: *SimIo) SimReady {
        if (self.seed == 0) return self.ready.remove(0);
        self.rng +%= 0x9e3779b97f4a7c15;
        var z = self.rng;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z ^= z >> 31;
        return self.ready.remove((z % (self.ready.items.len as u64)) as usize);
    }

    fn run_ready(self: *SimIo, r: SimReady, main: *co.Fiber) void {
        self.steps += 1;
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
            unlink(t);
            const done = t.done;
            const ctx = t.ctx;
            mem.destroy(self.a, t);
            done(ctx);
        }
    }

    fn push_ready(self: *SimIo, r: SimReady) void {
        self.ready.push(self.a, r) catch #panic("io.SimIo: out of memory");
    }

    fn on_sim(self: *SimIo) bool {
        const cur = running orelse return false;
        return cur == self;
    }

    fn me(self: *SimIo) ?*co.Fiber {
        if (!self.on_sim()) return null;
        return co.current();
    }

    // 注入的故障：匹配的第 after 次以后、times 次以内给 err
    fn fault(self: *SimIo, op: FaultOp, path: []const u8) ?FsError {
        for (self.faults.items) |*f| {
            if (f.op != .any and f.op != op) continue;
            if (f.path.len > 0 and path.index_of(f.path) == null) continue;
            f.seen += 1;
            if (f.seen <= f.after) continue;
            if (f.times != 0 and f.seen > f.after + f.times) continue;
            return f.err;
        }
        return null;
    }

    fn path_of(self: *const SimIo, f: File) []const u8 {
        return self.paths.get(f.handle) orelse "";
    }

    // ---------------------------------------------------------------- Io 的方法

    pub fn open(self: *SimIo, path: []const u8, opts: OpenOptions) FsError!File {
        if (self.fault(.open, path)) |e| return e;
        const f = try open_file(path, opts, false);
        const copy = mem.dupe(self.a, u8, path) catch {
            close_file(f);
            return error.out_of_memory;
        };
        self.paths.put(self.a, f.handle, copy) catch {
            mem.free(self.a, copy);
            close_file(f);
            return error.out_of_memory;
        };
        return f;
    }

    pub fn close(self: *SimIo, f: File) void {
        if (self.paths.remove(f.handle)) |p| mem.free(self.a, p);
        close_file(f);
    }

    pub fn spawn(self: *SimIo, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        const f = co.spawn_raw(.{ .stack_size = self.stack_size }, start, ctx) catch return error.out_of_memory;
        self.live += 1;
        self.push_ready(.{ .fiber = f, .frame = null, .task = null });
        return f;
    }

    // 句柄是任务单元的地址加 1（同事件版）；在模拟跑的任务里起的挂在那个任务下面
    pub fn spawn_task(self: *SimIo, frame: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        const t = mem.create(self.a, SimTask) catch return error.out_of_memory;
        t.* = .{ .root = frame, .canceled = false, .wait = null, .done, .ctx, .parent = null, .first_child = null, .prev = null, .next = null };
        if (self.on_sim()) {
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

    pub fn cancel(self: *SimIo, unit: *anyopaque) void {
        const at = #int_from_ptr(unit);
        if (at & 1 != 0) {
            self.cancel_task(#ptr_from_int(*SimTask, at - 1));
            return;
        }
        const f = unit as *co.Fiber;
        if (f.canceled or f.is_done()) return;
        f.canceled = true;
        if (f.sched) |p| self.cancel_wait(p as *SimOp);
    }

    fn cancel_task(self: *SimIo, t: *SimTask) void {
        if (!t.canceled) {
            t.canceled = true;
            if (t.wait) |w| self.cancel_wait(w);
        }
        var c = t.first_child;
        while (c) |x| {
            const next = x.next;
            self.cancel_task(x);
            c = next;
        }
    }

    // 在睡的作废计时器、马上叫醒（等 futex 的不响应取消）
    fn cancel_wait(self: *SimIo, e: *SimOp) void {
        if (!e.timer) return;
        self.dead_timers.put(self.a, e.seq, true) catch #panic("io.SimIo: out of memory");
        e.op.res = .canceled;
        self.wake(e);
    }

    pub fn futex_wake(self: *SimIo, addr: *const u32, all: bool) void {
        var i: usize = 0;
        while (i < self.waiters.items.len) {
            if (self.waiters.items[i].addr != addr) {
                i += 1;
                continue;
            }
            const w = self.waiters.remove(i);
            self.wake(w.op);
            if (!all) break;
        }
        sync.futex_wake(addr, all); // 不在模拟里等的
    }

    pub fn tcp_listen(self: *SimIo, addr: Address) NetError!Socket {
        _ = self;
        _ = addr;
        return error.net_failed;
    }

    pub fn local_listen(self: *SimIo, path: []const u8) NetError!Socket {
        _ = self;
        _ = path;
        return error.net_failed;
    }

    pub fn udp_bind(self: *SimIo, addr: Address) NetError!Socket {
        _ = self;
        _ = addr;
        return error.net_failed;
    }

    pub fn close_socket(self: *SimIo, s: Socket) void {
        _ = self;
        _ = s;
    }

    pub fn watch_open(self: *SimIo, path: []const u8) FsError!i64 {
        _ = self;
        _ = path;
        return error.access_denied;
    }

    pub fn process_spawn(self: *SimIo, cmd: *const Command) ProcessError!Child {
        _ = self;
        return blocking().process_spawn(cmd);
    }

    pub fn process_kill(self: *SimIo, c: *Child) void {
        _ = self;
        blocking().process_kill(c);
    }

    // ---------------------------------------------------------------- 等的操作

    pub fn submit(self: *SimIo, op: *Op) bool {
        const e = sim_op(op);
        e.* = .{ .op, .fiber = null, .frame = null, .task = null, .timer = false, .seq = 0 };
        if (op.frame) |h| {
            if (self.on_sim()) {
                if (self.cur_task) |t| {
                    if (t.canceled and cancels(op.req)) {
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

    // 在模拟的有栈协程里让出；别的线程上（不在模拟里）照阻塞版做
    fn wait_here(self: *SimIo, e: *SimOp) void {
        const op = e.op;
        if (self.me()) |fib| {
            if (fib.canceled and cancels(op.req)) {
                op.res = canceled_res(op.req);
                return;
            }
            e.fiber = fib;
            if (!self.start(e)) return;
            fib.sched = e;
            co.park();
            return;
        }
        if (self.on_sim() and self.cur_task != null) #panic("io.SimIo: a task waited with a blocking call; await the _op version");
        op.res = do_blocking(op.req);
    }

    fn wake(self: *SimIo, e: *SimOp) void {
        if (e.fiber) |f| {
            f.sched = null;
            self.push_ready(.{ .fiber = f, .frame = null, .task = null });
        } else {
            if (e.task) |t| t.wait = null;
            self.push_ready(.{ .fiber = null, .frame = e.frame, .task = e.task });
        }
    }

    // 开始一个操作：要等的返回 true（到时 wake），马上有结果的填好 op.res 返回 false
    fn start(self: *SimIo, e: *SimOp) bool {
        const op = e.op;
        switch (op.req) {
            .sleep => |d| {
                self.seq += 1;
                e.seq = self.seq;
                e.timer = true;
                self.timers.push(self.a, .{ .deadline = self.now_ns +| d.ns, .seq = e.seq, .op = e }) catch #panic("io.SimIo: out of memory");
                op.res = .done;
                return true;
            },
            .futex_wait => |w| {
                op.res = .done;
                if (#atomic_load(w.addr, .acquire) != w.expect) return false;
                self.waiters.push(self.a, .{ .addr = w.addr, .op = e }) catch #panic("io.SimIo: out of memory");
                return true;
            },
            .read => |r| {
                op.res = if (self.fault(.read, self.path_of(r.f))) |err| .{ .n = err } else do_blocking(op.req);
                return false;
            },
            .write => |w| {
                op.res = if (self.fault(.write, self.path_of(w.f))) |err| .{ .n = err } else do_blocking(op.req);
                return false;
            },
            .call, .process_wait => {
                op.res = do_blocking(op.req);
                return false;
            },
            .accept, .connect, .local_accept, .local_connect => op.res = .{ .sock = error.net_failed },
            .recv, .send, .send_to => op.res = .{ .sent = error.net_failed },
            .recv_from => op.res = .{ .dgram = error.net_failed },
            .watch_read => op.res = .{ .n = error.access_denied },
        }
        return false;
    }
};

// 取消时给结果的（同事件版：futex、call、等子进程不响应取消）
fn cancels(req: Req) bool {
    return switch (req) {
        .futex_wait, .call, .process_wait => false,
        else => true,
    };
}

fn unlink(t: *SimTask) void {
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

// run 收 async fn：主协程把它当任务起起来、等它做完
const SimTaskMain(F: type, A: type) = struct {
    fn main(io: Io, a: mem.Allocator, f: F, args: A) ResultOf(F) {
        const fut = future(io, a, f, args) catch #panic("io.SimIo.run: out of memory for the task");
        if (ResultOf(F) == void) {
            fut.wait();
        } else {
            return fut.wait();
        }
    }
};
