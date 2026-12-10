//! 无栈协程（syntax.md 第 19.1 节，LLVM 的协程 pass）：async fn 的返回类型决定是哪种。
//!
//!     async fn count(n: u32) co.Gen(u32) {          // 生成器：yield 出值
//!         for (0..n) |i| yield i as u32;
//!     }
//!     for (count(10)) |x| sum += x;                  // 直接接 for（不停 next() 到 null，结束时放掉帧）
//!
//!     async fn fetch(id: u32) co.Task(!u32) { … }    // 任务：return 结果
//!     async fn both() co.Task(!u32) {
//!         return try await fetch(1) + try await fetch(2); // await：对称转移去跑它、做完转回来
//!     }
//!     var t = both(); const n = try t.run();           // 不在 async fn 里：run() 跑完、拿结果
//!
//! 调用 async fn 不跑它的体：先挂起，第一次 next() / await / run() 才开始。帧在 mem.Gpa 的线程堆上（frame_alloc，按大小分档、
//! 同一个线程不加锁；LLVM 能证明不逃出调用方时把分配消掉；紧跟着调用就 await 的子任务，帧放进等它的任务的帧）。
//! 边界：一个生成器 / 任务只有一个主人（不要复制以后两边都用）；await / run() 以后任务就放掉了；next() 到 null 以后再 next() 还是 null；
//! 销毁挂起着的协程（deinit、for 提前 break）会跑它里面已经登记的 defer / scope 的释放。
//! 现在没有事件循环：任务里没有真正要等的东西，run() 一次 resume 就跑完（里面的 await 一个接一个跑）。
//! 还没做：事件版 Io 和它的事件循环、co.Stream(T) / for await、co.all / any、结构化并发和取消（第七批接着做）。

import std.mem;

/// 协程的帧（编译器生成的 async fn 调，大小在 LLVM 的 CoroSplit 里才定）：mem.Gpa 的线程堆，按大小分档、同一个线程不加锁，
/// 大的找系统；直接调 Gpa 的方法，不经接口值。要不到 panic（协程没有分配失败的出路）
pub fn frame_alloc(size: usize) *anyopaque {
    var g: mem.Gpa = .{};
    const p = g.alloc(size, 16) orelse #panic("out of memory for a coroutine frame");
    return p as *anyopaque;
}

/// 还帧（带着大小，分得清走的哪一档）
pub fn frame_free(p: *anyopaque, size: usize) void {
    var g: mem.Gpa = .{};
    g.free(p as [*]u8, size, 16);
}

/// 生成器：async fn 返回它、体里 yield 出 T。编译器认的约定（不认名字）：第一个字段是协程的句柄、有 pub const Yield = T
pub const Gen(T: type) = struct {
    handle: *anyopaque,

    pub const Yield = T;

    /// 跑到下一个 yield、给出那个值；体跑完了是 null
    pub fn next(self: *Self) ?T {
        if (#coro_done(self.handle)) return null;
        #coro_resume(self.handle);
        if (#coro_done(self.handle)) return null;
        return #coro_promise(self.handle, T).*;
    }

    /// 放掉帧（挂起着的先跑它登记的 defer）
    pub fn deinit(self: *Self) void {
        #coro_destroy(self.handle);
    }
};

/// 任务的 promise（编译器认的布局：字段 0 是结果、字段 1 是等它的协程）
pub const TaskPromise(T: type) = struct {
    result: T,
    waiter: ?*anyopaque,
};

/// 任务：async fn 返回它、体里 return T、里面可以 await 别的任务。编译器认的约定：第一个字段是句柄、
/// 有 pub const Output = T 和 pub const Promise（上面那个布局）
pub const Task(T: type) = struct {
    handle: *anyopaque,

    pub const Output = T;
    pub const Promise = TaskPromise(T);

    /// 不在 async fn 里时：跑完它、拿结果、放掉帧（async fn 里写 await t）
    @releases
    pub fn run(self: *Self) T {
        #coro_resume(self.handle);
        if (!#coro_done(self.handle)) #panic("co.Task.run: the task waits for something to happen, and there's no event loop yet");
        defer #coro_destroy(self.handle);
        if (T == void) {
            return;
        } else {
            return #coro_promise(self.handle, TaskPromise(T)).result;
        }
    }

    /// 不要它的结果了：放掉帧（没开始的就不跑了）
    pub fn deinit(self: *Self) void {
        #coro_destroy(self.handle);
    }
};
