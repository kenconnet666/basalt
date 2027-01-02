//*
任务池（std.md 第 3.1 节，自己写的工作窃取，参考 enkiTS、Chase-Lev、Rayon）：

    const pool = try tasks.Pool.init(a, .{}); // 给的就是指针
    defer pool.deinit();
    try tasks.group(pool, |g| => {
        const mesh = try g.spawn(load_mesh, .{ a, "level.mesh" });
        lv.mesh = try mesh.wait(); // load_mesh 会失败，这里给它的结果
    });
    tasks.parallel_for(pool, pixels.len, .{ .min_range = 1024 }, |r| => {
        for i in [r.start..r.end) { pixels[i] = shade(i); }
    });

做法：每个干活的线程一个 Chase-Lev 双端队列（自己从底下推、取，别的线程从顶上偷）；不是池子线程的（主线程）spawn 进一个带锁的
公共队列。没活的线程在信号量上睡。等的时候这个线程先去干别的任务，不会因为等待把池子占死（同 enkiTS 的 WaitForTask）。
threads = 0 时所有任务在 spawn 时就在调用的线程上按顺序跑（可重复、好查问题）。
优先级：g.spawn_with(.{ .priority = .high }, f, args)。.high、.low 各一个全局的先进先出队列，.normal 照旧（每个线程的双端队列 + 公共队列）；
找活时先 .high、再 .normal、最后 .low（只是先后，不抢正在跑的；.low 在一直有活的时候可能一直轮不到）。
取消往里传：任务里起的组以那个任务所在的组为父，外面的组取消了，里面的组没开始的任务也不跑（is_canceled 看到祖先）。
任务返回了错误、没人 wait 它：组结束时 group 交出 error.task_failed（不悄悄丢掉；要具体的错误就 wait 那个 Future）。
钉在主线程上：g.spawn_with(.{ .on = .main }, f, args)（只能在主线程调的图形 API 这类）。主线程是建池子的那个线程，它在等
（Future.wait、组结束、parallel_for）时、或者自己调 pool.run_main()（每帧调一次）时跑这些；池子的线程不碰它们。
边界：Future 归组管，组结束后再用是错的（debug 档组结束时把 Future 标成死的、放进池子的隔离区留一阵，再 wait / is_done 就 panic）；
任务里 panic 结束进程；数据竞争不查；池子的线程里等一个钉在主线程上的任务、主线程又不等不跑 run_main 就是死锁。
debug 档一个任务跑了很久不让出（Options.slow_task_ms，默认 1 秒）时警告一次（多半是在任务里阻塞地等 IO）。
*//

import builtin;
import std.core.mem;
import std.core.time;
import std.sys; // sys.warn：std.diag.log 在上面一层
import std.thread.thread;
import std.core.atomic;
import std.thread.sync;
import std.core.collections;
import std.core.sort;

pub const Priority = enum { high, normal, low };

// 在哪个线程上跑：池子的哪个线程都行，或者钉在主线程（建池子的线程）上
pub const On = enum { any, main };

pub const SpawnOptions = struct {
    priority: Priority = .normal,
    on: On = .any,
};

pub const Options = struct {
    threads: ?usize = null, // 池子自己的线程数（调用 wait / 等组的线程另外也干活）：不写是核数减一，0 是就在调用的线程上按顺序跑
    queue_size: usize = 1024, // 每个线程的队列能放几个（满了就在 spawn 的线程上直接跑）
    slow_task_ms: u64 = 1000, // debug 档：一个任务跑这么久不让出就警告一次（多半是在任务里阻塞地等 IO）；0 是不查
};

// 队列里放的：一个任务（Future 的开头就是它）
// 一个任务：run 干活，finish 交出结果（Future 标成做完、组的计数减一……）；分开是为了池子在两步之间查跑了多久：
// 警告在交出结果之前打，等它的那边看到结果时警告已经出来了（先后一定）
const Task = struct {
    run: *fn (?*anyopaque) void,
    data: ?*anyopaque,
    finish: ?*fn (?*anyopaque) void = null,
};

// ---------------------------------------------------------------- Chase-Lev 双端队列

const Deque = struct {
    @align(8) top: i64 = 0, // 偷的一头（别的线程）
    @align(8) bottom: i64 = 0, // 自己的一头
    buf: []?*Task,
    mask: i64,

    // 自己推：满了返回 false
    fn push(self: *Deque, t: *Task) bool {
        const b = #atomic_load(&self.bottom, .relaxed);
        const tp = #atomic_load(&self.top, .acquire);
        if (b - tp > self.mask) return false;
        #atomic_store(&self.buf[(b & self.mask) as usize], t, .relaxed);
        #fence(.release);
        #atomic_store(&self.bottom, b + 1, .relaxed);
        return true;
    }

    // 自己取（后进先出：刚推的还在缓存里）
    fn pop(self: *Deque) ?*Task {
        const b = #atomic_load(&self.bottom, .relaxed) - 1;
        #atomic_store(&self.bottom, b, .relaxed);
        #fence(.seq_cst);
        const tp = #atomic_load(&self.top, .relaxed);
        if (tp > b) { // 空的
            #atomic_store(&self.bottom, b + 1, .relaxed);
            return null;
        }
        var t = #atomic_load(&self.buf[(b & self.mask) as usize], .relaxed);
        if (tp == b) { // 最后一个：和偷的抢
            if (#atomic_cmpxchg(&self.top, tp, tp + 1, .seq_cst, .relaxed) != null) t = null;
            #atomic_store(&self.bottom, b + 1, .relaxed);
        }
        return t;
    }

    // 别的线程偷（先进先出）；抢输了返回 null（调用方换一个再试）
    fn steal(self: *Deque) ?*Task {
        const tp = #atomic_load(&self.top, .acquire);
        #fence(.seq_cst);
        const b = #atomic_load(&self.bottom, .acquire);
        if (tp >= b) return null;
        const t = #atomic_load(&self.buf[(tp & self.mask) as usize], .relaxed);
        if (#atomic_cmpxchg(&self.top, tp, tp + 1, .seq_cst, .relaxed) != null) return null;
        return t;
    }
};

// ---------------------------------------------------------------- 池子

const Worker = struct {
    pool: *Pool,
    index: usize,
    deque: Deque,
};

threadlocal var current: ?*Worker = null; // 这个线程是池子的哪个线程（不是池子的是 null）
threadlocal var thread_mark: u8 = 0; // 它的地址认线程（主线程是哪个）

fn this_thread() usize {
    return #int_from_ptr(&thread_mark);
}

const quarantine_size: usize = 64;

pub const Pool = struct {
    a: mem.Allocator,
    workers: []Worker,
    threads: []thread.Thread(void),
    inject: sync.Locked(collections.Deque(*Task)), // 不是池子线程的 spawn 进这里：先进先出（主线程先派的先跑；以前是 List 的后进先出，池子线程醒得晚时倒着跑）
    prio: [2]PrioQueue = .{ .{}, .{} }, // .high、.low 的（先进先出）；.normal 不在这里
    wake: sync.Semaphore = .{},
    sleepers: atomic.Atomic(u32) = .{},
    stopping: atomic.Atomic(bool) = .{},
    rr: atomic.Atomic(u32) = .{}, // 偷的时候从哪个开始（轮着来）
    slow_task_ms: u64 = 1000,
    warned_slow: atomic.Atomic(bool) = .{},
    main_thread: usize = 0, // 建池子的线程（钉在主线程上的任务只有它跑）
    main_q: PrioQueue = .{}, // 钉在主线程上的（先进先出）
    quarantine: sync.Locked(collections.Deque(Owned)) = .{ .value = .{} }, // debug 档：组结束了的 Future 先放这里留一阵（再用就 panic）

    /// 一共几个线程干活（等结果的那个也算）：要自己定一批多大、几块时照它
    @also_called("size", "num_threads", "worker_count", "concurrency", "parallelism", "len")
    pub fn thread_count(self: *const Pool) usize {
        return self.workers.len + 1;
    }

    pub fn init(a: mem.Allocator, opts: Options) !*Pool {
        var cap: usize = 16;
        while (cap < opts.queue_size) cap *= 2;
        const n = opts.threads ?? thread.cpu_count() -| 1;
        const workers = mem.alloc(a, Worker, n);
        const threads = mem.alloc(a, thread.Thread(void), n);
        const self = mem.create(a, Pool);
        self.* = .{
            .a,
            .workers,
            .threads,
            .inject = .{ .value = .{} },
            .main_thread = this_thread(),
            .slow_task_ms = opts.slow_task_ms
        };
        for *w, i in workers, [0..) {
            const buf = mem.alloc(a, ?*Task, cap);
            w.* = .{ .pool = self, .index = i, .deque = .{ .buf, .mask = (cap - 1) as i64 } };
        }
        for *t, i in threads, [0..) {
            t.* = thread.spawn(a, .{ .name = "tasks" }, worker_main, .{&workers[i]}) catch |err| {
                if (err == error.unsupported) { self.alone(); break; }
                self.shutdown(workers.len, i);
                return err;
            };
        }
        return self;
    }

    // 起不了线程的平台（WebAssembly）：一个干活的也没有，任务由等结果的那一方一个个做完（help）——程序照样跑，只是不并行
    fn alone(self: *Pool) void {
        for *w in self.workers { mem.free(self.a, w.deque.buf); }
        mem.free(self.a, self.workers);
        mem.free(self.a, self.threads);
        self.workers = &.{};
        self.threads = &.{};
    }

    // 等正在跑的做完、停掉线程（排着队的不跑了）
    pub fn deinit(self: *Pool) void {
        self.shutdown(self.workers.len, self.threads.len);
    }

    // 初始化中途失败时只等待已启动的线程，只释放已有队列的缓冲区。必须等工作线程退出后才释放 workers。
    fn shutdown(self: *Pool, ready: usize, started: usize) void {
        self.stopping.store(true, .release);
        self.wake.release(started as u32 + 1);
        for *t in self.threads[0..started] { t.join(); }
        for *w in self.workers[0..ready] { mem.free(self.a, w.deque.buf); }
        mem.free(self.a, self.workers);
        mem.free(self.a, self.threads);
        self.inject.with_lock(|queue| => queue.deinit(self.a));
        for *q in &self.prio { q.deinit(self.a); }
        self.main_q.deinit(self.a);
        self.quarantine.with_lock(|queue| => {
            while (queue.pop_front()) |o| o.free(o.p, self.a);
            queue.deinit(self.a);
        });
        mem.destroy(self.a, self);
    }

    // 主线程（建池子的线程）上跑完排着的钉在主线程上的任务（每帧调一次；等 Future、组结束时也会跑）；返回跑了几个
    pub fn run_main(self: *Pool) usize {
        if (this_thread() != self.main_thread)
            #panic("tasks.Pool.run_main: only the thread that made the pool runs its main-thread tasks");
        var n: usize = 0;
        while (self.main_q.pop()) |t| {
            self.execute(t);
            n += 1;
        }
        return n;
    }

    // 组结束了的 Future：debug 档标成死的、放进隔离区（满了放掉最早的），别的档直接放
    fn retire(self: *Pool, o: Owned) void {
        if (builtin.mode != .debug) {
            o.free(o.p, self.a);
            return;
        }
        o.kill(o.p);
        self.quarantine.with_lock(|queue| => {
            queue.push_back(self.a, o);
            if (queue.len() > quarantine_size) {
                const old = queue.pop_front().!;
                old.free(old.p, self.a);
            }
        });
    }

    // 放进队列（.normal）：池子的线程放自己的队列，别的放公共队列；满了返回 false（调用方直接跑）
    fn submit(self: *Pool, t: *Task) bool {
        if (current) |w| {
            if (w.pool == self) {
                if (!w.deque.push(t)) return false;
                self.notify();
                return true;
            }
        }
        var queued = false;
        self.inject.with_lock(|queue| => {
            queue.push_back(self.a, t);
            queued = true;
        });
        if (!queued) return false;
        self.notify();
        return true;
    }

    // .high / .low 放各自的队列（和 submit 分开：优先级在调用处是常量，分开以后一遍 -O2 就去掉用不到的那个；
    // 合成一个带参数的函数时，常量要内联以后才看得出，要第二遍 -O2 才把参数消掉，o2-again 查到）
    fn submit_prio(self: *Pool, t: *Task, prio: Priority) bool {
        if (!self.prio[(prio as usize) >> 1].push(self.a, t)) return false; // .high 是 0、.low 是 2：右移一位就是下标
        self.notify();
        return true;
    }

    fn notify(self: *Pool) void {
        if (self.sleepers.load(.acquire) > 0) self.wake.release(1);
    }

    // 找一个任务：（主线程上）钉在主线程上的、.high 的、自己的队列、公共队列、偷别人的、.low 的
    fn find(self: *Pool) ?*Task {
        if (self.main_q.count.load(.acquire) != 0 and this_thread() == self.main_thread) {
            if (self.main_q.pop()) |t| return t;
        }
        if (self.prio[0].pop()) |t| return t;
        if (current) |w| {
            if (w.pool == self) {
                if (w.deque.pop()) |t| return t;
            }
        }
        var injected: ?*Task = null;
        self.inject.with_lock(|queue| => { injected = queue.pop_front(); });
        if (injected) |t| return t;
        const n = self.workers.len;
        const start = self.rr.fetch_add(1, .relaxed) as usize;
        for k in [0..n) {
            const w = &self.workers[(start + k) % n];
            if (w.deque.steal()) |t| return t;
        }
        return self.prio[1].pop();
    }

    // 干一个任务（等的时候调）；没有可干的返回 false
    fn help(self: *Pool) bool {
        const t = self.find() ?? return false;
        self.execute(t);
        return true;
    }

    // 跑一个任务再交出结果：debug 档量跑了多久，太久不让出时警告一次（在交出结果之前，先后一定）；交出以后 t 可能已经放掉了，不再碰
    fn execute(self: *Pool, t: *Task) void {
        const finish = t.finish;
        const data = t.data;
        if (builtin.mode == .debug and self.slow_task_ms > 0) {
            const t0 = time.Instant.now();
            t.run(data);
            const took = t0.elapsed().ms();
            if (took >= self.slow_task_ms and !self.warned_slow.swap(true, .relaxed))
                sys.warn($"tasks: a task ran {took} ms without yielding (blocking on IO in a task holds a pool thread: use Io, or a thread of its own)");
        } else {
            t.run(data);
        }
        if (finish != null) finish(data);
    }
};

// 一个优先级的队列：带锁的先进先出；空的时候不碰锁（个数是原子的）
const PrioQueue = struct {
    q: sync.Locked(collections.Deque(*Task)) = .{ .value = .{} },
    count: atomic.Atomic(u32) = .{},

    fn push(self: *PrioQueue, a: mem.Allocator, t: *Task) bool {
        var queued = false;
        self.q.with_lock(|queue| => {
            queue.push_back(a, t);
            _ = self.count.fetch_add(1, .release);
            queued = true;
        });
        return queued;
    }

    fn pop(self: *PrioQueue) ?*Task {
        if (self.count.load(.acquire) == 0) return null;
        var result: ?*Task = null;
        self.q.with_lock(|queue| => {
            result = queue.pop_front();
            if (result != null) _ = self.count.fetch_sub(1, .release);
        });
        return result;
    }

    fn deinit(self: *PrioQueue, a: mem.Allocator) void {
        self.q.with_lock(|queue| => queue.deinit(a));
    }
};

fn worker_main(w: *Worker) void {
    current = w;
    const pool = w.pool;
    while (!pool.stopping.load(.acquire)) {
        if (pool.help()) continue;
        // 没活：登记成睡着的，再看一眼（免得错过刚放进来的），睡
        _ = pool.sleepers.fetch_add(1, .acq_rel);
        if (pool.help()) {
            _ = pool.sleepers.fetch_sub(1, .acq_rel);
            continue;
        }
        if (!pool.stopping.load(.acquire)) pool.wake.acquire();
        _ = pool.sleepers.fetch_sub(1, .acq_rel);
    }
}

// ---------------------------------------------------------------- 任务组和 Future

// 一个任务的结果；wait 拿结果（等的时候这个线程去干别的任务），wait 几次都是同一个结果
pub const Future(F: type, A: type) = struct {
    task: Task,
    f: F,
    args: A,
    result: #return_type(F),
    alive: u32 = future_alive, // 组结束时（debug 档）改成 future_dead：再用就 panic
    done: u32 = 0,
    failed: u32 = 0, // 返回了错误
    trail: Trail = .{}, // 它的来路
    waited: u32 = 0, // 有人 wait 过（看到了错误）
    group: *Group,

    fn exec(p: ?*anyopaque) void {
        const self = p.! as *Self;
        const outer = current_group; // 任务里起的组以这个组为父（help 时会套着跑别的任务：存下、换回）
        current_group = self.group;
        if (#return_type(F) == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
            if (#type_kind(#return_type(F)) == .error_union) {
                if (self.result) |_| {} else |_| {
                    self.trail = Trail.pack(&self.result);
                    #atomic_store(&self.failed, 1, .relaxed);
                }
            }
        }
        current_group = outer;
    }

    // 交出结果：标成做完、组的计数减一（之后等它的那边可能马上放掉它）
    fn publish(p: ?*anyopaque) void {
        const self = p.! as *Self;
        #atomic_store(&self.done, 1, .release);
        self.group.pending.done();
    }

    // 返回了错误、没人 wait 过：那个错误（来路接到这个线程上）
    fn unobserved(p: ?*anyopaque) ?anyerror {
        const self = p.! as *Self;
        if (comptime #type_kind(#return_type(F)) == .error_union) {
            if (#atomic_load(&self.failed, .relaxed) == 0 or #atomic_load(&self.waited, .relaxed) != 0) return null;
            if (self.result) |_| return null else |e| {
                self.trail.adopt();
                return e;
            }
        } else {
            return null;
        }
    }

    fn destroy(p: ?*anyopaque, a: mem.Allocator) void {
        const self = p.! as *Self;
        self.trail.deinit();
        mem.destroy(a, self);
    }

    fn kill(p: ?*anyopaque) void {
        #atomic_store(&(p.! as *Self).alive, future_dead, .relaxed);
    }

    fn check_alive(self: *const Self) void {
        if (builtin.mode == .debug and #atomic_load(&self.alive, .relaxed) != future_alive)
            #panic("tasks.Future used after its group ended (a Future belongs to its group: wait for it inside the group)");
    }

    pub fn wait(self: *Self) #return_type(F) {
        self.check_alive();
        #atomic_store(&self.waited, 1, .relaxed);
        const pool = self.group.pool;
        var idle: u32 = 0;
        while (#atomic_load(&self.done, .acquire) == 0) {
            if (pool.help()) {
                idle = 0;
            } else {
                idle += 1;
                if (idle < 64) #spin_hint() else thread.yield_now();
            }
        }
        if (#return_type(F) == void) {
            return;
        } else {
            self.trail.adopt();
            return self.result;
        }
    }

    pub fn is_done(self: *const Self) bool {
        self.check_alive();
        return #atomic_load(&self.done, .acquire) != 0;
    }
};

const future_alive: u32 = 0xA11FE;
const future_dead: u32 = 0xDEAD;

const Owned = struct {
    p: ?*anyopaque,
    free: *fn (?*anyopaque, mem.Allocator) void,
    unobserved: *fn (?*anyopaque) ?anyerror,
    kill: *fn (?*anyopaque) void,
};

threadlocal var current_group: ?*Group = null; // 这个线程正在跑的任务属于哪个组（没有是 null）

// 结构化的任务组：group(pool, |g| => { … }) 结束时等组里的全部做完、放掉它们的 Future
pub const Group = struct {
    pool: *Pool,
    parent: ?*Group = null, // 任务里起的组：那个任务所在的组（取消往里传）
    pending: sync.WaitGroup = .{},
    canceled: atomic.Atomic(bool) = .{},
    owned: sync.Locked(collections.RawList(Owned)) = .{ .value = .{} },
    unobserved: ?anyerror = null, // wait 时查到：有任务返回了错误、没人 wait 它（起得最早的那个的）

    // 起一个任务跑 f(args…)；args 是元组，按值拷进去。组取消了以后起的不跑（结果是没初始化的，不要 wait）
    @runs_later
    pub fn spawn(self: *Group, f: $F, @like(F) args: $A = .{}) !*Future(F, A) {
        return self.spawn_with(.{}, f, args);
    }

    // 同 spawn，带选项（优先级）
    @runs_later
    pub fn spawn_with(self: *Group, opts: SpawnOptions, f: $F, @like(F) args: $A = .{}) !*Future(F, A) {
        const a = self.pool.a;
        const fut = mem.create(a, Future(F, A));
        // 整个初始化（mem.create 不填字段的默认值：一个个赋值会漏掉后加的字段）
        fut.* = .{
            .task = .{ .run = Future(F, A).exec, .finish = Future(F, A).publish, .data = fut },
            .f,
            .args,
            .result = undefined,
            .group = self
        };
        self.owned.with_lock(|list| => {
            list.push(a, .{
                .p = fut,
                .free = Future(F, A).destroy,
                .unobserved = Future(F, A).unobserved,
                .kill = Future(F, A).kill
            });
        });
        if (self.is_canceled()) {
            #atomic_store(&fut.done, 1, .release);
            return fut;
        }
        self.pending.add(1);
        if (opts.on == .main) { // 钉在主线程上：排进主线程的队列（主线程上 spawn 的也排着，等它等的时候跑）
            if (!self.pool.main_q.push(self.pool.a, &fut.task)) {
                if (this_thread() == self.pool.main_thread) self.pool.execute(&fut.task)
                else #panic("tasks: out of memory queueing a main-thread task");
            }
            return fut;
        }
        const queued = self.pool.workers.len > 0
            and (if (opts.priority == .normal) self.pool.submit(&fut.task)
                else self.pool.submit_prio(&fut.task, opts.priority));
        if (!queued) self.pool.execute(&fut.task); // 没有线程、队列满了：就地跑（照样跑完再交出结果）
        return fut;
    }

    // 没开始的任务不跑了（已经在跑的照跑完）
    pub fn cancel(self: *Group) void {
        self.canceled.store(true, .release);
    }

    // 这个组或者它外面的哪个组取消了
    pub fn is_canceled(self: *const Group) bool {
        var g: ?*const Group = self;
        while (g) |x| {
            if (x.canceled.load(.acquire)) return true;
            g = x.parent;
        }
        return false;
    }

    // 等组里的全部做完（等的时候这个线程也干活），放掉 Future；再调一次什么都不做。
    // 有任务返回了错误、没人 wait 它时记在 unobserved 里
    pub fn wait(self: *Group) void {
        while (#atomic_load(&self.pending.pending, .acquire) != 0) {
            if (!self.pool.help()) thread.yield_now();
        }
        self.owned.with_lock(|list| => {
            for o in list.items {
                if (self.unobserved == null) self.unobserved = o.unobserved(o.p);
                self.pool.retire(o);
            }
            list.deinit(self.pool.a);
            list.* = .{};
        });
    }
};

// 任务组等到所有任务结束。回调返回错误时先取消尚未开始的任务，再等待并交回错误。
// 有任务返回了错误、没人 wait 它时交出那个错误（几个都是的话，起得最早的那个）。在任务里起的组以那个任务的组为父
pub fn group(pool: *Pool, body: Fn(*Group) !void) !void {
    var g = Group{ .pool, .parent = current_group };
    body(&g) catch |err| {
        g.cancel();
        g.wait();
        return err;
    };
    g.wait();
    if (g.unobserved) |e| return e;
}

// ---------------------------------------------------------------- parallel_for

pub const Range = struct { start: usize, end: usize };

pub const ForOptions = struct {
    min_range: usize = 1, // 一块至少这么多（太碎的话排队的开销比干活还大）
};

const Chunk = struct {
    task: Task,
    body: Fn(Range) void,
    r: Range,
    left: *sync.WaitGroup,

    fn exec(p: ?*anyopaque) void {
        const self = p.! as *Chunk;
        self.body(self.r);
    }

    fn publish(p: ?*anyopaque) void {
        const self = p.! as *Chunk;
        self.left.done();
    }
};

// 把 [0, n) 切块并行跑 body（切块放进队列，空了的线程去偷）；全部做完才返回，等的时候调用的线程也干活。
// body 写在括号里的 lambda（要交给别的线程，不能是贴进来的回调）：它的上下文在调用方的栈上，这里等全部做完才返回，没问题
pub fn parallel_for(pool: *Pool, n: usize, opts: ForOptions, body: Fn(Range) void) void {
    const threads = pool.workers.len + 1;
    const step = #max(opts.min_range, n.div_ceil(threads * 4)); // 每个线程大约四块，偷起来均匀
    if (n <= step or pool.workers.len == 0) {
        body(.{ .start = 0, .end = n });
        return;
    }
    const chunks = n.div_ceil(step);
    const cs = mem.try_alloc(pool.a, Chunk, chunks) catch {
        body(.{ .start = 0, .end = n }); // 分配不到：就在这里整段跑
        return;
    };
    var left = sync.WaitGroup{};
    left.add(chunks as u32);
    for *c, i in cs, [0..) {
        c.* = .{
            .task = .{ .run = Chunk.exec, .finish = Chunk.publish, .data = c },
            .body,
            .r = .{ .start = i * step, .end = #min(n, (i + 1) * step) },
            .left = &left
        };
        if (i > 0 and !pool.submit(&c.task)) pool.execute(&c.task); // 第一块留给自己
    }
    pool.execute(&cs[0].task);
    while (#atomic_load(&left.pending, .acquire) != 0) {
        if (!pool.help()) thread.yield_now();
    }
    mem.free(pool.a, cs);
}

/// 同 sort.sort_by（稳定的），几个线程一起排；一段不到几千个的划不来，就在这里排。less 是几个线程同时调的，别改外面的东西：
///     tasks.parallel_sort_by(pool, a, rows, |x, y| => x.time < y.time);
@also_called("par_sort_by", "par_sort", "parallel_sort", "sort_parallel", "sort_by")
pub fn parallel_sort_by(pool: *Pool, a: mem.Allocator, items: []$T, less: Fn(*const T, *const T) bool) void {
    const threads = pool.workers.len + 1;
    var pieces: usize = 1;
    while (pieces < threads and items.len / (pieces * 2) >= 2048) pieces *= 2;
    if (pieces == 1) return sort.sort_by(a, items, less);
    const n = items.len;
    const edge: Fn(usize) usize = |i| => n * i / pieces;
    parallel_for(pool, pieces, .{ .min_range = 1 }, |r| => {
        for i in [r.start..r.end) { sort.sort_by(a, items[edge(i)..edge(i + 1)], less); }
    });
    const buf = mem.alloc(a, T, n);
    defer mem.free(a, buf);
    var src = items;
    var dst = buf;
    var width: usize = 1;
    while (width < pieces) : (width *= 2) { // 两两归并；一趟里归并的对数少了，一对拆成几份一起并，不让最后一趟只有一个线程忙
        const pairs = pieces / (width * 2);
        const parts = threads.div_ceil(pairs);
        const from = src;
        const to = dst;
        const w = width;
        parallel_for(pool, pairs * parts, .{ .min_range = 1 }, |r| => {
            for i in [r.start..r.end) {
                const at = i / parts * w * 2;
                const lo = edge(at);
                const x = from[lo..edge(at + w)];
                const y = from[edge(at + w)..edge(at + w * 2)];
                const all = x.len + y.len;
                const d0 = all * (i % parts) / parts;
                const d1 = all * (i % parts + 1) / parts;
                const x0 = taken(x, y, d0, less);
                const x1 = taken(x, y, d1, less);
                sort.merge(x[x0..x1], y[d0 - x0 .. d1 - x1], to[lo + d0 .. lo + d1], less);
            }
        });
        src = to;
        dst = from;
    }
    if (src.ptr != items.ptr) mem.copy(items, src);
}

// x、y 稳定地并起来（一样的 x 在前），头 d 个里有几个是 x 的
fn taken(x: []const $T, y: []const T, d: usize, less: Fn(*const T, *const T) bool) usize {
    var lo = d -| y.len;
    var hi = #min(d, x.len);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (less(&y[d - mid - 1], &x[mid])) hi = mid else lo = mid + 1;
    }
    return lo;
}

/// 每个元素并行算一遍 f，结果按原来的次序放进从 a 分配的切片：`const sums = tasks.parallel_map(pool, a, files, |f| => hash_of(f));`
/// a 只在这里（调用的线程）用；f 在别的线程上跑，里面要内存用线程安全的（heap.gpa()，或者 f 里自己开一个区）。
/// f 会失败时结果是 []!T，一个个看；有一个失败就算整个失败的用 try_parallel_map
@also_called("map", "par_map", "pmap", "par_iter", "map_parallel")
pub fn parallel_map(
    pool: *Pool, a: mem.Allocator, xs: []const $T, f: Fn(T) $R, opts: ForOptions = .{ .min_range = 1 }
) []R {
    const out = mem.alloc(a, R, xs.len);
    parallel_for(pool, xs.len, opts, |r| => { for i in [r.start..r.end) { out[i] = f(xs[i]); } });
    return out;
}

/// 同 parallel_map，f 会失败、有一个失败就算整个失败的：都成了给结果；有失败的给次序最前的那个错误（和线程的快慢无关），
/// 排在它后面还没开始的不再跑：`const hashes = try tasks.try_parallel_map(pool, a, files, |f| => hash_file(f));`
/// 失败时已经算好的那些丢掉：R 里有要放的（内存、句柄）时用 parallel_map，自己一个个看
@also_called("try_map", "parallel_try_map", "try_par_map")
pub fn try_parallel_map(
    pool: *Pool, a: mem.Allocator, xs: []const $T, f: Fn(T) !$R, opts: ForOptions = .{ .min_range = 1 }
) ![]R {
    const out = mem.alloc(a, R, xs.len);
    errdefer mem.free(a, out);
    try all_or_first(pool, xs.len, opts, |i| => { out[i] = try f(xs[i]); });
    return out;
}

/// 就地改每个元素、没有结果要收的：`tasks.parallel_each(pool, pieces, |p| => p.sort());`。f 在别的线程上跑，只动给它的那一个
@also_called("for_each", "par_each", "par_iter_mut", "parallel_for_each", "parallel_foreach", "each")
pub fn parallel_each(pool: *Pool, xs: []$T, f: Fn(*T) void, opts: ForOptions = .{ .min_range = 1 }) void {
    parallel_for(pool, xs.len, opts, |r| => { for *x in xs[r.start..r.end] { f(x); } });
}

/// 同 parallel_each，f 会失败：给次序最前的那个错误，排在它后面还没开始的不再跑（同 try_parallel_map）
@also_called("try_each", "parallel_try_each", "try_for_each")
pub fn try_parallel_each(pool: *Pool, xs: []$T, f: Fn(*T) !void, opts: ForOptions = .{ .min_range = 1 }) !void {
    return all_or_first(pool, xs.len, opts, |i| => f(&xs[i]));
}

// 0 到 n 各跑一次 one；有失败的给次序最前的那个（连着它的来路），排在它后面还没开始的不再跑
fn all_or_first(pool: *Pool, n: usize, opts: ForOptions, one: Fn(usize) !void) !void {
    var bad = n; // 失败的里次序最前的
    var why: ?anyerror = null;
    var trail: Trail = .{};
    defer trail.deinit();
    var lock: sync.Mutex = .{};
    parallel_for(pool, n, opts, |r| => {
        for i in [r.start..r.end) {
            if (i > #atomic_load(&bad, .relaxed)) return;
            const got = one(i);
            if (got) |_| {} else |e| {
                lock.with_lock(|| => {
                    if (i < bad) {
                        #atomic_store(&bad, i, .relaxed);
                        why = e;
                        trail.deinit();
                        trail = Trail.pack(&got);
                    }
                });
                return;
            }
        }
    });
    if (why) |e| {
        trail.adopt();
        return e;
    }
}

// 并行的聚合（第十五批：取代查询写法的 .par()，自己定的，见 syntax.md 第 14.1 节）：[0, n) 照 parallel_for 切块，每块从 init 起各自聚合进
// 自己的一份（body 收这一块的范围和那一份的指针，块里照常写查询），全部做完按块的先后 merge 进结果——结果是确定的，收集的保序。
// init 要是“单位元”（求和的 0、空的 List）：它既是每块的起点、也是结果的起点。body、merge 写在括号里的 lambda（body 交给别的线程）
//     const total = tasks.parallel_reduce(pool, xs.len, .{}, 0 as u64, |r, acc| => {
//         acc.* += seq.of(xs[r.start..r.end]).filter(|x| => x % 3 == 0).sum();
//     }, |acc, part| => {
//         acc.* += part;
//     });
pub fn parallel_reduce(
    pool: *Pool, n: usize, opts: ForOptions, init: $R, body: Fn(Range, *R) void, merge: Fn(*R, R) void
) R {
    var out = init;
    const threads = pool.workers.len + 1;
    const step = #max(opts.min_range, n.div_ceil(threads * 4));
    if (n <= step or pool.workers.len == 0) {
        body(.{ .start = 0, .end = n }, &out);
        return out;
    }
    const chunks = n.div_ceil(step);
    const parts = mem.try_alloc(pool.a, R, chunks) catch { // 分配不到：就在这里整段跑
        body(.{ .start = 0, .end = n }, &out);
        return out;
    };
    for *p in parts { p.* = init; }
    parallel_for(pool, chunks, .{ .min_range = 1 }, |cr| => {
        for ci in [cr.start..cr.end) { body(.{ .start = ci * step, .end = #min(n, (ci + 1) * step) }, &parts[ci]); }
    });
    for p in parts { merge(&out, p); }
    mem.free(pool.a, parts);
    return out;
}

import std.core.random;
import std.core.testing;

test "并行排序：和一个线程排的一样，相等的保持先后" {
    const a = testing.allocator();
    var pool = try Pool.init(a, .{ .threads = 6 });
    defer pool.deinit();
    const Row = struct { key: u32, at: u32 };
    var rng = random.Random.init(9);
    for n in [_]usize{ 0, 1, 5000, 40_000, 100_003 } {
        const xs = mem.alloc(a, Row, n);
        defer mem.free(a, xs);
        for *x, i in xs, [0..) { x.* = .{ .key = rng.range(u32, 0, n as u32 / 7 + 1), .at = i as u32 }; }
        const ys = mem.dupe(a, Row, xs);
        defer mem.free(a, ys);
        sort.sort_by(a, xs, |x, y| => x.key < y.key);
        parallel_sort_by(pool, a, ys, |x, y| => x.key < y.key);
        for x, y in xs, ys { try #expect(x.key == y.key and x.at == y.at); }
    }
}
