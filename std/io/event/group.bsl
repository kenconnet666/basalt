//*
一组并发跑的函数（std.md 第 3.3 节的任务组）：spawn 起、wait 等全部做完、cancel 取消还在跑的。搭在 Io 的 spawn / cancel / futex 上，
阻塞版是一个函数一个线程、事件版是一个函数一个有栈协程，同一段代码两边都能跑。

    var g = io.Group.init(fs, a);
    defer g.deinit(); // 中途出错、提前返回：取消还在跑的、等它们退出（它们用着这里的局部变量，不等不行）
    try g.spawn(load, .{ fs, "a.txt", &out[0] });
    try g.spawn(load, .{ fs, "b.txt", &out[1] });
    try g.join(); // 都做完；有一个出错的交出那个错误，它一出错别的就都取消了

取消（事件版）：组里还在跑的协程正在等的、以后要等的操作返回 error.canceled（逐层显式清理并返回），已经做完的照常返回；
wait 照样等它们退出。阻塞版的线程打不断：cancel 只是记下，函数照常跑完（with_timeout 等到函数做完、超过了照样报 timed_out）。
函数返回 void 或者 !void（2026-12-30 自己定的，同 Go 的 errgroup）：自己处理好了错误的写 void，用 g.wait() 等；会出错的一个失败就算这组
失败，用 try g.join() 等——只写了 wait、deinit 的，错误也不悄悄丢掉，往标准错误打一行。要结果的用 Future。
边界：wait 以前 Group 不能挪走、不能放（做完的那个要回来减计数）；
函数、参数放在从 a 分配的一块里：做完的先挂在组里，下一次 spawn、等的时候由这边放——a 可以是不加锁的 Arena，
干活的线程一概不碰它（2026-12-31；原来在干活的线程上放，macOS 的 CI 抓到两个线程同时动一个 Arena）。
Future 表示可稍后等待的并发操作，取结果时释放。每个 Future 都要等一次，包括取消的。几个一起等：全部做完逐个 wait，
等最先做完的用 select，限时用 with_timeout。
*//

import std.core.mem;
import std.core.time;
import std.core.collections.{RawList};
import std.sys;
import std.thread.{Trail};
import ..fs.{Io};
import ..process.{catch_stop};

const no_slot: usize = ~(0 as usize);

pub const Group = struct {
    io: Io,
    a: mem.Allocator,
    pending: u32,
    units: RawList(?*anyopaque), // 事件版：还在跑的协程（做完的那一格清空）；阻塞版不记
    canceled: bool,
    closing: bool = false, // deinit 了：不要了，取消以后收拾时出的错不说
    failing: u32 = 0, // 有一个出错了：抢到它的那个写下面两样（阻塞版的几个线程可能一起出错）
    failed: ?anyerror = null, // 头一个出的错；join 交出去以后清空
    trail: Trail = .{}, // 它的来路
    over: usize = 0, // 做完了、还没放的任务（*Done 的链，原子的）

    pub fn init(io: Io, a: mem.Allocator) Group {
        return .{ .io, .a, .pending = 0, .units = .{}, .canceled = false };
    }

    // 起一个：f(args…) 并发地跑（组已经取消了的话，起来的也是取消了的）。f 返回 void 或者 !void
    @runs_later
    pub fn spawn(self: *Group, f: $F, @like(F) args: $A = .{}) !void {
        _ = try self.spawn_unit(f, args);
    }

    // 同 spawn，另外给出这个单元的票：cancel_unit 只取消它（JSON-RPC 的 $/cancelRequest 取消一个请求）。
    // 阻塞版没有能取消的句柄（线程里的阻塞调用打不断）、记不下的，票是 null
    @runs_later
    pub fn spawn_unit(self: *Group, f: $F, @like(F) args: $A = .{}) !?usize {
        const R = #return_type(F);
        const V = if (#type_kind(R) == .error_union) #elem(R) else R; // noreturn：一直接连接的循环，出错、取消才完
        if (V != void and V != noreturn)
            #compile_error("io.Group.spawn: the function must return void or !void (for a result use io.future)");
        self.sweep();
        const job = mem.create(self.a, Job(F, A));
        job.f = f;
        job.args = args;
        job.g = self;
        job.slot = no_slot;
        _ = #atomic_rmw(&self.pending, .add, 1, .acq_rel);
        if (self.io.spawn(Job(F, A).entry, job)) |unit| {
            return self.record(unit, &job.slot);
        } else |e| {
            _ = #atomic_rmw(&self.pending, .sub, 1, .acq_rel);
            mem.destroy(self.a, job);
            return e;
        }
    }

    // 有句柄的（事件版）：还没跑，记下它在哪一格（单线程，不会和它自己清那一格撞上）；记不下就取消不了它，照样跑。给出格子的下标（票）
    fn record(self: *Group, unit: ?*anyopaque, slot: *usize) ?usize {
        const u = unit ?? return null;
        self.units.push(self.a, u);
        if (self.canceled) self.io.cancel(u);
        const at = self.units.items.len - 1;
        slot.* = at;
        return at;
    }

    // 只取消票对着的那一个（它已经做完了就什么也不做）
    pub fn cancel_unit(self: *Group, ticket: usize) void {
        if (ticket >= self.units.items.len) return;
        if (self.units.items[ticket]) |u| self.io.cancel(u);
    }

    // 取消组里还在跑的（它们等的操作返回 error.canceled）；之后再 spawn 的也是取消了的
    pub fn cancel(self: *Group) void {
        self.canceled = true;
        for u in self.units.items {
            if (u) |x| self.io.cancel(x);
        }
    }

    /// 取消还在跑的，等它们都退出。起完就写 defer g.deinit()：只 cancel 不等的话，它们还用着的局部变量先没了。
    /// 已经 wait 过的再调什么也不做
    @also_called("close", "stop", "cancel_and_wait", "shutdown")
    pub fn deinit(self: *Group) void {
        self.closing = true;
        self.cancel();
        self.wait();
    }

    // 等起过的都做完（不管取消没有）。起的函数会出错的用 join：这里只把错误打出来
    @releases
    pub fn wait(self: *Group) void {
        self.settle();
        const e = self.failed ?? return;
        self.failed = null;
        self.trail.deinit();
        sys.warn($"io.Group: a function in the group failed: {e} (wait for it with 'try g.join()')");
    }

    /// 等起过的都做完；有一个出错了交出那个错误（头一个出的，带着来路）——它一出错，别的就都取消了
    @also_called("wait_all", "finish", "join_all", "try_wait")
    @releases
    pub fn join(self: *Group) !void {
        self.settle();
        const e = self.failed ?? return;
        self.failed = null;
        self.trail.adopt();
        self.trail.deinit();
        return e;
    }

    /// 等起过的都做完；被要求停下（Ctrl+C、kill、关窗口：process.catch_stop）时取消还在跑的、等它们退出。一直跑着的服务最外面用它：
    ///
    ///     try g.spawn(|| => http.serve(.{ .port = 8080 }, handle));
    ///     try g.spawn(watch_config, .{fs});
    ///     try g.join_until_stop();
    ///
    /// 里面有一个出错的照 join：取消别的、交出那个错误——自己写 while (!stop.is_set()) 的看不见里面已经停了
    @also_called("run_until_stop", "wait_for_signal", "until_signal", "serve_forever")
    @releases
    pub fn join_until_stop(self: *Group) !void {
        const stop = catch_stop();
        while (true) {
            const n = #atomic_load(&self.pending, .acquire);
            if (n == 0) break;
            if (stop.is_set()) {
                self.cancel();
                break;
            }
            self.io.futex_wait_within(&self.pending, n, .from_ms(100), false) catch {}; // 信号处理函数里叫不醒事件循环：隔一会儿看一眼
        }
        return self.join();
    }

    fn settle(self: *Group) void {
        while (true) {
            const n = #atomic_load(&self.pending, .acquire);
            if (n == 0) break;
            self.io.futex_wait(&self.pending, n);
        }
        self.sweep();
        self.units.deinit(self.a);
    }

    // 放掉做完的那些：只在起任务、等任务的这边
    fn sweep(self: *Group) void {
        var at = #ptr_from_int(?*Done, #atomic_rmw(&self.over, .xchg, 0, .acquire));
        while (at) |d| {
            at = d.next;
            d.drop(d.job, self.a);
        }
    }

    // 里面的一个出错了：头一个记下来、取消别的。取消了以后各自交出来的 error.canceled 不算
    fn note(self: *Group, r: *const $R) void {
        if (r.*) |_| return else |e| {
            if (self.canceled and (e == error.canceled or self.closing)) return;
            if (#atomic_rmw(&self.failing, .xchg, 1, .acq_rel) != 0) return;
            self.failed = e;
            self.trail = Trail.pack(r);
            self.cancel();
        }
    }

    // 一个做完了：不再取消它（事件版，同一个线程）；计数减到 0 时叫醒 wait 的
    fn finished(self: *Group, slot: usize) void {
        if (slot != no_slot) {
            self.units.items[slot] = null;
            // 一直开着的服务：末尾空出来的格子去掉，别越攒越长
            var n = self.units.items.len;
            while (n != 0 and self.units.items[n - 1] == null) n -= 1;
            self.units.items = self.units.items[0..n];
        }
        const io = self.io; // 计数减到 0 以后组可能马上就没了：先拿出来
        if (#atomic_rmw(&self.pending, .sub, 1, .acq_rel) == 1) io.futex_wake(&self.pending, true);
    }
};

// 做完了的一个任务：怎么放掉它
const Done = struct {
    next: ?*Done = null, job: *anyopaque = undefined, drop: *const fn (*anyopaque, mem.Allocator) void = undefined
};

// 交给 Io.spawn 的一块：函数、参数、属于哪个组、在组的哪一格
const Job(F: type, A: type) = struct {
    f: F,
    args: A,
    g: *Group,
    slot: usize,
    over: Done,

    fn drop(p: *anyopaque, a: mem.Allocator) void { mem.destroy(a, p as *Self); }

    fn entry(p: ?*anyopaque) void {
        const self = p.! as *Self;
        const g = self.g;
        if (#return_type(F) == void) {
            #call(self.f, self.args);
        } else {
            const r = #call(self.f, self.args);
            g.note(&r);
        }
        const slot = self.slot;
        self.over = .{ .job = self, .drop = Self.drop };
        var top = #atomic_load(&g.over, .relaxed);
        while (true) {
            self.over.next = #ptr_from_int(?*Done, top);
            top = #atomic_cmpxchg_weak(&g.over, top, #int_from_ptr(&self.over), .release, .relaxed) ?? break;
        }
        g.finished(slot); // 从这里起 self、g 都可能没了
    }
};

// ---------------------------------------------------------------- Future / select

//*
一个并发跑的 f(args…) 和它的返回值。由 io.future 起，wait 一次拿结果（同时放掉它）。
done：0 在跑、1 结果好了（做完的那边还在叫人）、2 做完的那边不再碰它了（wait 等到 2 才放）
*//
pub const Future(F: type, A: type) = struct {
    f: F,
    args: A,
    result: #return_type(F),
    trail: Trail, // 返回了错误：来路，wait 那边接上
    done: u32,
    io: Io,
    a: mem.Allocator,
    unit: ?*anyopaque, // 事件版的协程（取消用）；阻塞版是空
    notify: ?*SelectWord, // 正在 select 它的：做完时叫一声

    fn entry(p: ?*anyopaque) void {
        const self = p.! as *Self;
        if (#return_type(F) == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
            self.trail = Trail.pack(&self.result);
        }
        self.finished();
    }

    fn finished(self: *Self) void {
        self.unit = null; // 事件版的协程做完就收掉了：之后 cancel 不再碰它
        #atomic_store(&self.done, 1, .seq_cst);
        if (#atomic_rmw(&self.notify, .xchg, null, .seq_cst)) |w| w.signal(self.io); // 拿到指针的一方持有一份引用
        const io = self.io;
        #atomic_store(&self.done, 2, .release); // 之后不再碰 self：wait 可能马上放掉它
        io.futex_wake(&self.done, true);
    }

    // 等它做完、拿返回值，放掉 Future（之后不能再用）
    pub fn wait(self: *Self) #return_type(F) {
        while (true) {
            const d = #atomic_load(&self.done, .acquire);
            if (d == 2) break;
            self.io.futex_wait(&self.done, d);
        }
        if (#return_type(F) == void) {
            mem.destroy(self.a, self);
        } else {
            const r = self.result;
            self.trail.adopt();
            self.trail.deinit();
            mem.destroy(self.a, self);
            return r;
        }
    }

    // 做完了没（做完了 wait 马上返回）
    pub fn is_done(self: *const Self) bool {
        return #atomic_load(&self.done, .acquire) != 0;
    }

    // 取消（事件版：它等的操作返回 error.canceled；阻塞版的线程打不断）；照样要 wait
    pub fn cancel(self: *Self) void {
        if (self.unit) |u| self.io.cancel(u);
    }

    // 给 select 的把手
    pub fn selectable(self: *Self) Selectable {
        return .{ .done = &self.done, .notify = &self.notify };
    }
};

// 起一个并发的 f(args…)（阻塞版一个线程、事件版一个协程），返回它的 Future（从 a 分配，wait 时放）
@runs_later
pub fn future(io: Io, a: mem.Allocator, f: $F, @like(F) args: $A = .{}) !*Future(F, A) {
    const fut = mem.create(a, Future(F, A));
    fut.f = f;
    fut.args = args;
    fut.trail = .{};
    fut.done = 0;
    fut.io = io;
    fut.a = a;
    fut.unit = null;
    fut.notify = null;
    if (io.spawn(Future(F, A).entry, fut)) |unit| {
        fut.unit = unit;
    } else |e| {
        mem.destroy(a, fut);
        return e;
    }
    return fut;
}

// select 的一项：Future.selectable() 给的
pub const Selectable = struct { done: *const u32, notify: *?*SelectWord };

// select 等的计数（堆上、带引用计数）：做完的那边从 Future 的 notify xchg 到它就持有一份引用，叫完再放；
// select 返回前把没被拿走的那几份收回来，等拿走的都还了，由它放（做完的那边在别的线程上，不碰它的分配器）
pub const SelectWord = struct {
    seq: u32,
    refs: u32,

    fn signal(self: *SelectWord, io: Io) void {
        _ = #atomic_rmw(&self.seq, .add, 1, .release);
        io.futex_wake(&self.seq, true);
        // 还了以后它可能马上就没了：只拿地址去叫
        if (#atomic_rmw(&self.refs, .sub, 1, .acq_rel) == 1) io.futex_wake(&self.refs, true);
    }
};

// 等 items 里任何一个做完，返回它的下标（不拿结果：之后对它 wait 马上返回）；已经有做完的就是最前面那个。
// 同一个 Future 同时只能在一个 select 里；等的时候不响应取消
pub fn select(io: Io, a: mem.Allocator, items: []const Selectable) usize {
    for it, i in items, [0..) {
        if (#atomic_load(it.done, .acquire) != 0) return i;
    }
    const w = mem.create(a, SelectWord);
    w.* = .{ .seq = 0, .refs = items.len as u32 };
    for it in items {
        if (#atomic_rmw(it.notify, .xchg, w, .seq_cst) != null)
            #panic("io.select: a future is already in another select");
    }
    var found: usize = 0;
    outer: while (true) {
        const seen = #atomic_load(&w.seq, .acquire);
        for it, i in items, [0..) {
            if (#atomic_load(it.done, .seq_cst) != 0) {
                found = i;
                break :outer;
            }
        }
        io.futex_wait(&w.seq, seen);
    }
    for it in items { // 没被做完的那边拿走的引用收回来
        if (#atomic_rmw(it.notify, .xchg, null, .seq_cst) != null) _ = #atomic_rmw(&w.refs, .sub, 1, .acq_rel);
    }
    while (true) {
        const n = #atomic_load(&w.refs, .acquire);
        if (n == 0) break;
        io.futex_wait(&w.refs, n);
    }
    mem.destroy(a, w);
    return found;
}

// ---------------------------------------------------------------- 限时

/// 跑 f(args…)，给它的结果；超过 d 还没做完就取消它（它等的操作返回 error.canceled）、等它退出，返回 error.timed_out。
///     const text = try io.with_timeout(fs, a, .from_secs(5), load, .{ fs, a, url });
pub fn with_timeout(
    io: Io, a: mem.Allocator, d: time.Duration, f: $F, @like(F) args: $A = .{}
) !Value(#return_type(F)) {
    const R = #return_type(F);
    var x = Timed(F, A){ .f, .args, .g = Group.init(io, a), .result = undefined };
    try x.g.spawn(Timed(F, A).run, .{&x});
    x.g.spawn(Timed(F, A).limit, .{ &x, io, d }) catch |e| {
        x.g.wait();
        return e;
    };
    x.g.wait();
    if (comptime #type_kind(R) == .error_union) {
        return x.result catch |e| return if (x.timed_out) error.timed_out else e; // 刚好做成了的照给：里面也许有要放的
    } else {
        if (x.timed_out) return error.timed_out;
        if (R != void) return x.result;
    }
}

// !T 是 T，别的照旧
fn Value(R: type) type {
    return if (#type_kind(R) == .error_union) #elem(R) else R;
}

const Timed(F: type, A: type) = struct {
    f: F,
    args: A,
    g: Group,
    result: #return_type(F),
    done: bool = false,
    timed_out: bool = false,

    // 做完了就取消组：计时器不用再等（自己正在跑，取消自己只是记下）
    fn run(self: *Self) void {
        if (#return_type(F) == void) #call(self.f, self.args) else self.result = #call(self.f, self.args);
        self.done = true;
        self.g.cancel();
    }

    fn limit(self: *Self, io: Io, d: time.Duration) void {
        io.sleep(d) catch return; // 被取消：函数先做完了
        if (self.done) return;
        self.timed_out = true;
        self.g.cancel();
    }
};
