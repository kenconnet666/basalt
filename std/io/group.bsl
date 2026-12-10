//! 一组并发跑的函数（std.md 第 3.3 节的任务组）：spawn 起、wait 等全部做完、cancel 取消还在跑的。搭在 Io 的 spawn / cancel / futex 上，
//! 阻塞版是一个函数一个线程、事件版是一个函数一个协程，同一段代码两边都能跑。
//!
//!     var g = io.Group.init(fs, a);
//!     try g.spawn(load, .{ fs, "a.txt", &out[0] });     // 函数 + 参数元组（按值拷进去）
//!     try g.spawn(load, .{ fs, "b.txt", &out[1] });
//!     g.wait();                                          // 等两个都做完
//!
//!     io.with_timeout(fs, a, .from_secs(5), fetch, .{ fs, url, &body }) catch |e| …   // 超时：取消它，返回 error.timed_out
//!
//! 取消（事件版）：组里还在跑的协程正在等的、以后要等的操作返回 error.canceled（try 一路退出去、defer 照跑），已经做完的照常返回；
//! wait 照样等它们退出。阻塞版的线程打不断：cancel 只是记下，函数照常跑完（with_timeout 等到函数做完、超过了照样报 timed_out）。
//! 边界：函数返回 void（要结果、错误的以后用 Future）；wait 以前 Group 不能挪走、不能放（做完的那个要回来减计数）；
//! 函数、参数放在从 a 分配的一块里，做完就放。
//! 还没做：Future（结果和错误）、select、结构化的 try g.group(…) |g| { … } 写法、阻塞版的取消。

import std.mem;
import std.time;
import std.collections.{List};
import std.io.{Io, SpawnError};

const no_slot: usize = 0xFFFFFFFFFFFFFFFF;

pub const Group = struct {
    io: Io,
    a: mem.Allocator,
    pending: u32,
    units: List(?*anyopaque), // 事件版：还在跑的协程（做完的那一格清空）；阻塞版不记
    canceled: bool,

    pub fn init(io: Io, a: mem.Allocator) Group {
        return .{ .io = io, .a = a, .pending = 0, .units = .{}, .canceled = false };
    }

    /// 起一个：f(args…) 并发地跑（组已经取消了的话，起来的也是取消了的）
    pub fn spawn(self: *Group, f: $F, args: $A) SpawnError!void {
        if (#return_type(F) != void) #compile_error("io.Group.spawn: the function must return void (results and errors: Future, not done yet)");
        const job = mem.create(self.a, Job(F, A)) catch return error.out_of_memory;
        job.f = f;
        job.args = args;
        job.g = self;
        job.slot = no_slot;
        _ = #atomic_rmw(&self.pending, .add, 1, .acq_rel);
        if (self.io.spawn(Job(F, A).entry, job)) |unit| {
            // 有句柄的（事件版）：协程还没跑，记下它在哪一格（单线程，不会和它自己清那一格撞上）
            if (unit) |u| {
                var recorded = true;
                self.units.push(self.a, u) catch {
                    recorded = false; // 记不下就取消不了它，照样跑
                };
                if (recorded) job.slot = self.units.items.len - 1;
                if (self.canceled) self.io.cancel(u);
            }
        } else |e| {
            _ = #atomic_rmw(&self.pending, .sub, 1, .acq_rel);
            mem.destroy(self.a, job);
            return e;
        }
    }

    /// 取消组里还在跑的（它们等的操作返回 error.canceled）；之后再 spawn 的也是取消了的
    pub fn cancel(self: *Group) void {
        self.canceled = true;
        for (self.units.items) |u| {
            if (u) |x| self.io.cancel(x);
        }
    }

    /// 等起过的都做完（不管取消没有）
    pub fn wait(self: *Group) void {
        while (true) {
            const n = #atomic_load(&self.pending, .acquire);
            if (n == 0) break;
            self.io.futex_wait(&self.pending, n);
        }
        self.units.deinit(self.a);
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
        if (self.slot != no_slot) g.units.items[self.slot] = null; // 做完了：不再取消它（事件版，同一个线程）
        const io = g.io; // 计数减到 0 以后组可能马上就没了：先拿出来
        mem.destroy(g.a, self);
        if (#atomic_rmw(&g.pending, .sub, 1, .acq_rel) == 1) io.futex_wake(&g.pending, true);
    }
};

pub const TimeoutError = error{ timed_out, system_resources, out_of_memory };

const TimeoutState = struct { done: bool, timed_out: bool };

/// 跑 f(args…)，超过 d 还没做完就取消它（它等的操作返回 error.canceled）并返回 error.timed_out；做完了马上返回（计时器取消掉）
pub fn with_timeout(io: Io, a: mem.Allocator, d: time.Duration, f: $F, args: $A) TimeoutError!void {
    if (#return_type(F) != void) #compile_error("io.with_timeout: the function must return void");
    var st = TimeoutState{ .done = false, .timed_out = false };
    var g = Group.init(io, a);
    try g.spawn(Finish(F, A).run, .{ f, args, &g, &st });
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
