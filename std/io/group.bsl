//! 一组并发跑的函数（std.md 第 3.3 节的任务组）：spawn 起、wait 等全部做完。搭在 Io 的 spawn 和 futex 上，
//! 阻塞版是一个函数一个线程、事件版是一个函数一个协程，同一段代码两边都能跑。
//!
//!     var g = io.Group.init(fs, a);
//!     try g.spawn(load, .{ fs, "a.txt", &out[0] });     // 函数 + 参数元组（按值拷进去）
//!     try g.spawn(load, .{ fs, "b.txt", &out[1] });
//!     g.wait();                                          // 等两个都做完
//!
//! 边界：函数返回 void（要结果、错误的以后用 Future）；wait 以前 Group 不能挪走、不能放（做完的那个要回来减计数）；
//! 函数、参数放在从 a 分配的一块里，做完就放。
//! 还没做：Future（结果和错误）、取消整组、超时、结构化的 try g.group(…) |g| { … } 写法。

import std.mem;
import std.io.{Io, SpawnError};

pub const Group = struct {
    io: Io,
    a: mem.Allocator,
    pending: u32,

    pub fn init(io: Io, a: mem.Allocator) Group {
        return .{ .io = io, .a = a, .pending = 0 };
    }

    /// 起一个：f(args…) 并发地跑
    pub fn spawn(self: *Group, f: $F, args: $A) SpawnError!void {
        if (#return_type(F) != void) #compile_error("io.Group.spawn: the function must return void (results and errors: Future, not done yet)");
        const job = mem.create(self.a, Job(F, A)) catch return error.out_of_memory;
        job.f = f;
        job.args = args;
        job.g = self;
        _ = #atomic_rmw(&self.pending, .add, 1, .acq_rel);
        self.io.spawn(Job(F, A).entry, job) catch |e| {
            _ = #atomic_rmw(&self.pending, .sub, 1, .acq_rel);
            mem.destroy(self.a, job);
            return e;
        };
    }

    /// 等起过的都做完
    pub fn wait(self: *Group) void {
        while (true) {
            const n = #atomic_load(&self.pending, .acquire);
            if (n == 0) return;
            self.io.futex_wait(&self.pending, n);
        }
    }
};

// 交给 Io.spawn 的一块：函数、参数、属于哪个组
const Job(F: type, A: type) = struct {
    f: F,
    args: A,
    g: *Group,

    fn entry(p: ?*anyopaque) void {
        const self = p.? as *Self;
        #call(self.f, self.args);
        const g = self.g;
        const io = g.io; // 计数减到 0 以后组可能马上就没了：先拿出来
        mem.destroy(g.a, self);
        if (#atomic_rmw(&g.pending, .sub, 1, .acq_rel) == 1) io.futex_wake(&g.pending, true);
    }
};
