//*
一组并发跑的函数（std.md 第 3.3 节的任务组）：spawn 起、wait 等全部做完、cancel 取消还在跑的。搭在 Io 的 spawn / spawn_task /
cancel / futex 上，阻塞版是一个函数一个线程、事件版是一个函数一个协程，同一段代码两边都能跑。
交来的是 async fn（返回 co.Task）时当无栈任务跑：事件版交给循环、只占帧（任务里等 IO 用 await 能 await 的写法），阻塞版一个线程跑完。
任务里等组、等 Future 用 await g.wait_op() / await fut.wait_op()（同步的 wait 会卡住循环）。

    var g = io.Group.init(fs, a);
    g.spawn(load, .{ fs, "a.txt", &out[0] }) catch |err| return err;
    g.spawn(load, .{ fs, "b.txt", &out[1] }) catch |err| {
        g.wait();
        return err;
    };
    g.wait();

取消（事件版）：组里还在跑的协程正在等的、以后要等的操作返回 error.canceled（逐层显式清理并返回），已经做完的照常返回；
wait 照样等它们退出。阻塞版的线程打不断：cancel 只是记下，函数照常跑完（with_timeout 等到函数做完、超过了照样报 timed_out）。
边界：函数返回 void（要结果、错误的用 Future）；wait 以前 Group 不能挪走、不能放（做完的那个要回来减计数）；
函数、参数放在从 a 分配的一块里，做完就放。

无栈任务的等待入口：await_all(fs, tasks) 按输入顺序取回全部结果，await_any(fs, tasks) 取最先完成的下标和结果。
await_timeout(fs, duration, task) 给出状态和任务最终交回的值。超时会请求取消并等待收尾，阻塞版等线程结束后判断耗时。
Future 表示可稍后等待的并发操作，取结果时释放。每个 Future 都要等一次，包括取消的任务。
*//

import std.core.mem;
import std.core.time;
import std.core.co;
import std.core.collections.{List};

const no_slot: usize = ~(0 as usize);

pub const Group = struct {
    io: Io,
    a: mem.Allocator,
    pending: u32,
    units: List(?*anyopaque), // 事件版：还在跑的协程（做完的那一格清空）；阻塞版不记
    canceled: bool,

    pub fn init(io: Io, a: mem.Allocator) Group {
        return .{ .io, .a, .pending = 0, .units = .{}, .canceled = false };
    }

    // 起一个：f(args…) 并发地跑（组已经取消了的话，起来的也是取消了的）。f 返回 void；是 async fn 时返回 co.Task(void)，当无栈任务跑
    pub fn spawn(self: *Group, f: $F, args: $A) SpawnError!void {
        _ = self.spawn_unit(f, args) catch |err| return err;
    }

    // 同 spawn，另外给出这个单元的票：cancel_unit 只取消它（JSON-RPC 的 $/cancelRequest 取消一个请求）。
    // 阻塞版没有能取消的句柄（线程里的阻塞调用打不断）、记不下的，票是 null
    pub fn spawn_unit(self: *Group, f: $F, args: $A) SpawnError!?usize {
        if (comptime co.is_task(#return_type(F))) {
            if (co.TaskOutput(#return_type(F)) != void) #compile_error("io.Group.spawn: the task must return void (results and errors: Future)");
            const tj = mem.create(self.a, TaskJob(#return_type(F))) catch return error.out_of_memory;
            tj.task = #call(f, args);
            tj.g = self;
            tj.slot = no_slot;
            _ = #atomic_rmw(&self.pending, .add, 1, .acq_rel);
            if (self.io.spawn_task(tj.task.handle, TaskJob(#return_type(F)).done, tj)) |unit| {
                return self.record(unit, &tj.slot);
            } else |e| {
                _ = #atomic_rmw(&self.pending, .sub, 1, .acq_rel);
                tj.task.deinit();
                mem.destroy(self.a, tj);
                return e;
            }
        } else {
            if (#return_type(F) != void) #compile_error("io.Group.spawn: the function must return void (results and errors: Future)");
            const job = mem.create(self.a, Job(F, A)) catch return error.out_of_memory;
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
    }

    // 有句柄的（事件版）：还没跑，记下它在哪一格（单线程，不会和它自己清那一格撞上）；记不下就取消不了它，照样跑。给出格子的下标（票）
    fn record(self: *Group, unit: ?*anyopaque, slot: *usize) ?usize {
        const u = unit orelse return null;
        var recorded = true;
        self.units.push(self.a, u) catch {
            recorded = false;
        };
        if (self.canceled) self.io.cancel(u);
        if (!recorded) return null;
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

    // 等起过的都做完（不管取消没有）
    pub fn wait(self: *Group) void {
        while (true) {
            const n = #atomic_load(&self.pending, .acquire);
            if (n == 0) break;
            self.io.futex_wait(&self.pending, n);
        }
        self.units.deinit(self.a);
    }

    // 能 await 的 wait（任务里等组）
    pub async fn wait_op(self: *Group) co.Task(void) {
        while (true) {
            const n = #atomic_load(&self.pending, .acquire);
            if (n == 0) break;
            await futex_wait_op(self.io, &self.pending, n);
        }
        self.units.deinit(self.a);
    }

    // 一个做完了：不再取消它（事件版，同一个线程）；计数减到 0 时叫醒 wait 的
    fn finished(self: *Group, slot: usize) void {
        if (slot != no_slot) self.units.items[slot] = null;
        const io = self.io; // 计数减到 0 以后组可能马上就没了：先拿出来
        if (#atomic_rmw(&self.pending, .sub, 1, .acq_rel) == 1) io.futex_wake(&self.pending, true);
    }
};

// 交给 Io.spawn 的一块：函数、参数、属于哪个组、在组的哪一格
const Job(F: type, A: type) = struct {
    f: F,
    args: A,
    g: *Group,
    slot: usize,

    fn entry(p: ?*anyopaque) void {
        const self = p.? as *Self;
        #call(self.f, self.args);
        const g = self.g;
        const slot = self.slot;
        mem.destroy(g.a, self);
        g.finished(slot);
    }
};

// 交给 Io.spawn_task 的一块：任务（它的帧）、属于哪个组、在组的哪一格。根帧做完时 Io 调 done
const TaskJob(T: type) = struct {
    task: T,
    g: *Group,
    slot: usize,

    fn done(p: ?*anyopaque) void {
        const self = p.? as *Self;
        self.task.deinit();
        const g = self.g;
        const slot = self.slot;
        mem.destroy(g.a, self);
        g.finished(slot);
    }
};

// ---------------------------------------------------------------- Future / select

// f 的结果：async fn 是它的任务的结果，别的是返回值
pub fn ResultOf(F: type) type {
    if (comptime co.is_task(#return_type(F))) {
        return co.TaskOutput(#return_type(F));
    } else {
        return #return_type(F);
    }
}

//*
一个并发跑的 f(args…) 和它的返回值。由 io.future 起，wait 一次拿结果（同时放掉它）。f 是 async fn 时当无栈任务跑（结果是任务的结果）。
done：0 在跑、1 结果好了（做完的那边还在叫人）、2 做完的那边不再碰它了（wait 等到 2 才放）
*//
pub const Future(F: type, A: type) = struct {
    f: F,
    args: A,
    result: ResultOf(F),
    done: u32,
    io: Io,
    a: mem.Allocator,
    unit: ?*anyopaque, // 事件版的协程 / 任务单元（取消用）；阻塞版是空
    frame: ?*anyopaque, // 是任务时：它的帧（做完时取了结果放掉）
    notify: ?*SelectWord, // 正在 select 它的：做完时叫一声

    fn entry(p: ?*anyopaque) void {
        const self = p.? as *Self;
        if (ResultOf(F) == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
        }
        self.finished();
    }

    fn task_done(p: ?*anyopaque) void {
        const self = p.? as *Self;
        const h = self.frame.?;
        if (ResultOf(F) != void) self.result = #coro_promise(h, co.TaskPromise(ResultOf(F))).result;
        #coro_destroy(h);
        self.frame = null;
        self.finished();
    }

    fn finished(self: *Self) void {
        self.unit = null; // 事件版的协程、任务单元做完就收掉了：之后 cancel 不再碰它
        #atomic_store(&self.done, 1, .seq_cst);
        if (#atomic_rmw(&self.notify, .xchg, null, .seq_cst)) |w| w.signal(self.io); // 拿到指针的一方持有一份引用
        const io = self.io;
        #atomic_store(&self.done, 2, .release); // 之后不再碰 self：wait 可能马上放掉它
        io.futex_wake(&self.done, true);
    }

    // 等它做完、拿返回值，放掉 Future（之后不能再用）
    pub fn wait(self: *Self) ResultOf(F) {
        while (true) {
            const d = #atomic_load(&self.done, .acquire);
            if (d == 2) break;
            self.io.futex_wait(&self.done, d);
        }
        if (ResultOf(F) == void) {
            mem.destroy(self.a, self);
        } else {
            const r = self.result;
            mem.destroy(self.a, self);
            return r;
        }
    }

    // 能 await 的 wait（任务里等它）
    pub async fn wait_op(self: *Self) co.Task(ResultOf(F)) {
        while (true) {
            const d = #atomic_load(&self.done, .acquire);
            if (d == 2) break;
            await futex_wait_op(self.io, &self.done, d);
        }
        if (ResultOf(F) == void) {
            mem.destroy(self.a, self);
        } else {
            const r = self.result;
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

// 起一个并发的 f(args…)（阻塞版一个线程、事件版一个协程；async fn 当无栈任务跑），返回它的 Future（从 a 分配，wait 时放）
pub fn future(io: Io, a: mem.Allocator, f: $F, args: $A) SpawnError!*Future(F, A) {
    const fut = mem.create(a, Future(F, A)) catch return error.out_of_memory;
    fut.f = f;
    fut.args = args;
    fut.done = 0;
    fut.io = io;
    fut.a = a;
    fut.unit = null;
    fut.frame = null;
    fut.notify = null;
    if (comptime co.is_task(#return_type(F))) {
        var t = #call(f, args);
        fut.frame = t.handle;
        if (io.spawn_task(t.handle, Future(F, A).task_done, fut)) |unit| {
            fut.unit = unit;
        } else |e| {
            t.deinit();
            mem.destroy(a, fut);
            return e;
        }
    } else {
        if (io.spawn(Future(F, A).entry, fut)) |unit| {
            fut.unit = unit;
        } else |e| {
            mem.destroy(a, fut);
            return e;
        }
    }
    return fut;
}

// select 的一项：Future.selectable() 给的
pub const Selectable = struct { done: *const u32, notify: *?*SelectWord };

// select 等的计数（堆上、带引用计数）：做完的那边从 Future 的 notify xchg 到它就持有一份引用，叫完再放；
// select 返回时把没被拿走的那几份收回来。这样做完的那边不会往已经返回的 select 的栈上写
pub const SelectWord = struct {
    seq: u32,
    refs: u32,
    a: mem.Allocator,

    fn signal(self: *SelectWord, io: Io) void {
        _ = #atomic_rmw(&self.seq, .add, 1, .release);
        io.futex_wake(&self.seq, true);
        self.release();
    }

    fn release(self: *SelectWord) void {
        if (#atomic_rmw(&self.refs, .sub, 1, .acq_rel) == 1) mem.destroy(self.a, self);
    }
};

// 等 items 里任何一个做完，返回它的下标（不拿结果：之后对它 wait 马上返回）；已经有做完的就是最前面那个。
// 同一个 Future 同时只能在一个 select 里；等的时候不响应取消
pub fn select(io: Io, a: mem.Allocator, items: []const Selectable) mem.Error!usize {
    for it, i in items, [0..) {
        if (#atomic_load(it.done, .acquire) != 0) return i;
    }
    const w = mem.create(a, SelectWord) catch |err| return err;
    w.* = .{ .seq = 0, .refs = (items.len as u32) + 1, .a };
    for it in items {
        if (#atomic_rmw(it.notify, .xchg, w, .seq_cst) != null) #panic("io.select: a future is already in another select");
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
        if (#atomic_rmw(it.notify, .xchg, null, .seq_cst) != null) w.release();
    }
    w.release();
    return found;
}

// ---------------------------------------------------------------- 同时等几个任务

// 任务元组 Ts 的结果元组：每项是对应任务的结果（错误照原样）
pub fn Outputs(Ts: type) type {
    comptime var fs: [#fields(Ts).len]#StructField = undefined;
    for f, i in #fields(Ts), [0..) { fs[i] = .{ .name = f.name, .type = co.TaskOutput(f.type) }; }
    return #Struct(&fs);
}

// io.any 的结果：先做完的是第几个、它的结果
pub const First(T: type) = struct {
    index: usize,
    value: T,
};

// 几个结果类型一样的任务的 First
pub fn FirstOf(Ts: type) type {
    const fs = #fields(Ts);
    if (fs.len == 0) #compile_error("await_any requires at least one task");
    for f in fs {
        if (co.TaskOutput(f.type) != co.TaskOutput(fs[0].type)) #compile_error("io.any: the tasks must all give the same type");
    }
    return First(co.TaskOutput(fs[0].type));
}

const no_index: usize = ~(0 as usize);

// 一起等的几个任务的一项：属于哪次、第几个、它的帧、它的单元（取消用，做完清空）
const JoinSlot = struct { join: *JoinState, index: usize, frame: *anyopaque, unit: ?*anyopaque };

// 一起等的账（在 all / any 的帧里，等全部做完才离开）：还有几个没做完、第一个做完的、出没出错、是不是 any
const JoinState = struct {
    io: Io,
    pending: u32,
    first: usize,
    failed: u32,
    race: bool,
    slots: []JoinSlot,

    // 取消还没做完的（事件版；阻塞版的线程打不断，取消只是记下）
    fn cancel_rest(self: *JoinState) void {
        for s in self.slots {
            if (s.unit) |u| self.io.cancel(u);
        }
    }
};

// 一项做完（Io 在根帧做完时调，阻塞版在它的线程上）：记下第一个做完的；结果是错误、或者是 any 时取消别的；计数减到 0 叫醒等的
const JoinDone(Out: type) = struct {
    fn done(p: ?*anyopaque) void {
        const slot = p.? as *JoinSlot;
        const j = slot.join;
        // 只有事件循环持有可取消的句柄。阻塞线程不读写其他任务的槽。
        const cancellable = slot.unit != null;
        if (cancellable) slot.unit = null;
        _ = #atomic_cmpxchg(&j.first, no_index, slot.index, .acq_rel, .acquire);
        if (#type_kind(Out) == .error_union) {
            if (#coro_promise(slot.frame, co.TaskPromise(Out)).result) |_| {} else |_| {
                #atomic_store(&j.failed, 1, .release);
            }
        }
        if (cancellable and (j.race or #atomic_load(&j.failed, .acquire) != 0)) j.cancel_rest();
        const io = j.io;
        if (#atomic_rmw(&j.pending, .sub, 1, .acq_rel) == 1) io.futex_wake(&j.pending, true);
    }
};

// 事件版在当前任务让出之后才会恢复子任务。阻塞版可能立即完成，且没有取消句柄。
fn start_joined(j: *JoinState, index: usize, task: $T) bool {
    const slot = &j.slots[index];
    slot.* = .{ .join = j, .index, .frame = task.handle, .unit = null };
    const unit = j.io.spawn_task(task.handle, JoinDone(co.TaskOutput(T)).done, slot) catch #panic("io: can't start a joined task (out of memory)");
    if (unit) |handle| {
        slot.unit = handle;
        return true;
    }
    return false;
}

fn join_all(j: *JoinState, tasks: $Ts) co.Task(void) {
    for f, i in #fields(Ts), [0..) { _ = start_joined(j, i, #field(tasks, f.name)); }
    return wait_joined(j);
}

async fn wait_joined(j: *JoinState) co.Task(void) {
    while (true) {
        const n = #atomic_load(&j.pending, .acquire);
        if (n == 0) break;
        await futex_wait_op(j.io, &j.pending, n);
    }
}

//*
同时跑 tasks（元组，每项是一个任务）里的全部、都做完，结果按位置放进元组（每项是它的任务的结果，错误照原样）。
一项出错（结果是错误联合、是错误）就取消其余的（它们等的操作返回 error.canceled），照样等它们退出。tasks 交给它（帧在里面放掉）。
    const .{ a, b } = await io.all(fs, .{ fetch(fs, url1), count(fs) });
在循环跑的任务里只占帧；别处（有栈协程、阻塞版）也能 await（一个任务一个线程、等的时候阻塞）
*//
pub async fn all(io: Io, tasks: $Ts) co.Task(Outputs(Ts)) {
    var slots: [#fields(Ts).len]JoinSlot = undefined;
    var j = JoinState{ .io = io, .pending = #fields(Ts).len as u32, .first = no_index, .failed = 0, .race = false, .slots = &slots };
    await join_all(&j, tasks);
    var out: Outputs(Ts) = undefined;
    for f, i in #fields(Ts), [0..) {
        if (co.TaskOutput(f.type) != void) #field(out, f.name) = #coro_promise(slots[i].frame, co.TaskPromise(co.TaskOutput(f.type))).result;
        #coro_destroy(slots[i].frame);
    }
    return out;
}

// 同时跑几个结果类型一样的任务，给出先做完的那个（第几个、它的结果）；其余的取消、等它们退出、放掉
pub async fn any(io: Io, tasks: $Ts) co.Task(FirstOf(Ts)) {
    var slots: [#fields(Ts).len]JoinSlot = undefined;
    var j = JoinState{ .io = io, .pending = #fields(Ts).len as u32, .first = no_index, .failed = 0, .race = true, .slots = &slots };
    await join_all(&j, tasks);
    const Output = co.TaskOutput(#fields(Ts)[0].type);
    var r: FirstOf(Ts) = undefined;
    r.index = j.first;
    if (Output != void) r.value = #coro_promise(slots[j.first].frame, co.TaskPromise(Output)).result;
    for s in slots { #coro_destroy(s.frame); }
    return r;
}

// 超时只请求取消，等待双方退出后才回收帧。保留原任务的最终结果，让调用方能释放迟到的资源。
pub const TimedStatus = enum { completed, timed_out, canceled };
pub const Timed(T: type) = struct {
    status: TimedStatus,
    value: T,
};

async fn timeout_clock(io: Io, duration: time.Duration) co.Task(bool) {
    await sleep_op(io, duration) catch return false;
    return true;
}

pub async fn timed(io: Io, duration: time.Duration, task: $T) co.Task(Timed(co.TaskOutput(T))) {
    const Output = co.TaskOutput(T);
    var slots: [2]JoinSlot = undefined;
    var join = JoinState{ .io, .pending = 2, .first = no_index, .failed = 0, .race = true, .slots = &slots };
    const start = time.Instant.now();
    const cancellable = start_joined(&join, 0, task);
    if (cancellable) {
        _ = start_joined(&join, 1, timeout_clock(io, duration));
    } else {
        // 阻塞线程不可中断。省去无法取消的计时线程，快速完成时无需再等整个超时时间。
        _ = #atomic_rmw(&join.pending, .sub, 1, .acq_rel);
    }
    await wait_joined(&join);
    var result: Timed(Output) = undefined;
    if (!cancellable) {
        result.status = if (start.elapsed().ns >= duration.ns) .timed_out else .completed;
    } else {
        const expired = #coro_promise(slots[1].frame, co.TaskPromise(bool)).result;
        result.status = if (join.first == 0) .completed else if (expired) .timed_out else .canceled;
        #coro_destroy(slots[1].frame);
    }
    if (Output != void) result.value = #coro_promise(slots[0].frame, co.TaskPromise(Output)).result;
    #coro_destroy(slots[0].frame);
    return result;
}

pub const TimeoutError = error{ timed_out, system_resources, out_of_memory };

const TimeoutState = struct { done: bool, timed_out: bool };

// 跑 f(args…)，超过 d 还没做完就取消它（它等的操作返回 error.canceled）并返回 error.timed_out；做完了马上返回（计时器取消掉）
pub fn with_timeout(io: Io, a: mem.Allocator, d: time.Duration, f: $F, args: $A) TimeoutError!void {
    if (#return_type(F) != void) #compile_error("io.with_timeout: the function must return void");
    var st = TimeoutState{ .done = false, .timed_out = false };
    var g = Group.init(io, a);
    g.spawn(Finish(F, A).run, .{ f, args, &g, &st }) catch |err| return err;
    g.spawn(timer_then_cancel, .{ io, d, &g, &st }) catch |e| {
        g.wait();
        return e;
    };
    g.wait();
    if (st.timed_out) return error.timed_out;
}

// 跑完 f 就取消组（计时器不用再等；自己正在跑，取消自己只是记下）。包在泛型结构体里：实例上的 run 是普通函数，能当值交给 spawn
const Finish(F: type, A: type) = struct {
    fn run(f: F, args: A, g: *Group, st: *TimeoutState) void {
        #call(f, args);
        st.done = true;
        g.cancel();
    }
};

fn timer_then_cancel(io: Io, d: time.Duration, g: *Group, st: *TimeoutState) void {
    io.sleep(d) catch return; // 被取消：函数先做完了
    if (!st.done) {
        st.timed_out = true;
        g.cancel();
    }
}
