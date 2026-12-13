//*
协程（std.md 第 3.2 节）：无栈的（async fn，syntax.md 第 19.1 节，LLVM 的协程 pass）和有栈的（Coroutine，文件后半）。

无栈的：async fn 的返回类型决定是哪种。

    async fn count(n: u32) co.Gen(u32) {          // 生成器：yield 出值
        for (0..n) |i| yield i as u32;
    }
    for (count(10)) |x| sum += x;                  // 直接接 for（不停 next() 到 null，结束时放掉帧）

    async fn fetch(id: u32) co.Task(!u32) { … }    // 任务：return 结果
    async fn both() co.Task(!u32) {
        return try await fetch(1) + try await fetch(2); // await：对称转移去跑它、做完转回来
    }
    var t = both(); const n = try t.run();           // 不在 async fn 里：run() 跑完、拿结果

调用 async fn 不跑它的体：先挂起，第一次 next() / await / run() 才开始。帧在 mem.Gpa 的线程堆上（frame_alloc，按大小分档、
同一个线程不加锁；LLVM 能证明不逃出调用方时把分配消掉；紧跟着调用就 await 的子任务，帧放进等它的任务的帧）。
边界：一个生成器 / 任务只有一个主人（不要复制以后两边都用）；await / run() 以后任务就放掉了；next() 到 null 以后再 next() 还是 null；
销毁挂起着的协程（deinit、for 提前 break）会跑它里面已经登记的 defer / scope 的释放。
任务里等 IO：await 能 await 的写法（f.read_op(io, buf)、io.sleep_op(io, d)……，std.core.io）。交给 io.Group / io.future / Evented.run
跑的任务在事件版 Io 的循环里只占帧（等的时候挂起）；run() 就地跑完（在有栈协程里停协程、别处阻塞）。

有栈的：普通函数跑在自己的栈上，套多深都能让出（事件版 Io 等 IO 时就是这样让的；按帧推进的脚本；C 回调里挂起）。

    fn patrol(e: *Enemy) co.Error!void {
        while (true) {
            e.walk_to(0);  try co.wait_frames(60);       // 让出 60 次；被取消时返回 error.canceled
            e.walk_to(10); try co.wait_frames(60);
        }
    }
    var c = try co.spawn(.{}, patrol, .{ &enemy });
    defer c.deinit();
    c.resume();                                        // 每帧一次；跑到下一次让出或者做完
    // scope 结束：还挂着就取消它（让出返回 error.canceled，try 一路退出去、defer 照跑）再放掉栈

做法：栈按页向系统要（最下面一页是保护页，溢出就崩），函数、参数、结果放在栈的最上面；切换在运行时（bs_ctx_switch，
只换栈和被调用方保存的寄存器，Windows 连 TEB 里的栈范围一起换），别的都在这里。当前协程按线程记；协程里可以再 resume 别的协程。
边界：协程绑在创建它的线程上（debug 档换线程 resume 会 panic）；取消以后再让出也立刻返回 error.canceled（好一路 try 出去）；
取消以后还不做完（把 error.canceled 吞了又接着跑……又让出）的在 deinit 里 panic；栈默认 56 KB，按用途配。
    async fn lines(path: []const u8) co.Stream([]const u8) { … yield line; … }   // 异步序列：既 yield 又 await
    for await (lines("a.txt")) |l| n += 1;          // 只在任务 / 流里；不在 async fn 里用 next() / for
还没做：co.all / any、结构化并发和取消（第十批）。
*//

import builtin;
import std.core.mem;
import std.core.diag.prof; // --profile 时切换报给 Tracy 的纤程

// 协程的帧（编译器生成的 async fn 调，大小是编译期的常量）：先看这个线程的帧缓存，没有再找 mem.Gpa（线程堆，按大小分档、
// 同一个线程不加锁，大的找系统；直接调 Gpa 的方法，不经接口值）。要不到 panic（协程没有分配失败的出路）
pub fn frame_alloc(size: usize) *anyopaque {
    const k = (size + 15) / 16;
    if (builtin.sanitize == .none and k >= 1 and k <= cache_classes) {
        const c = &frame_cache;
        if (c.heads[k - 1]) |n| {
            c.heads[k - 1] = n.next;
            c.counts[k - 1] -= 1;
            return n as *anyopaque;
        }
        return gpa_alloc(k * 16); // 按档的大小要：放回来以后这一档的谁都能用
    }
    return gpa_alloc(size);
}

// 还帧（带着大小，分得清走的哪一档）
pub fn frame_free(p: *anyopaque, size: usize) void {
    const k = (size + 15) / 16;
    var g: mem.Gpa = .{};
    if (builtin.sanitize == .none and k >= 1 and k <= cache_classes) {
        const c = &frame_cache;
        if (c.counts[k - 1] < cache_depth) {
            const n = p as *CacheNode;
            n.next = c.heads[k - 1];
            c.heads[k - 1] = n;
            c.counts[k - 1] += 1;
            return;
        }
        g.free(p as [*]u8, k * 16, 16);
        return;
    }
    g.free(p as [*]u8, size, 16);
}

fn gpa_alloc(size: usize) *anyopaque {
    var g: mem.Gpa = .{};
    const p = g.alloc(size, 16) orelse #panic("out of memory for a coroutine frame");
    return p as *anyopaque;
}

// 帧的缓存：每个线程按 16 字节一档（到 512 字节）留着最近放掉的几块（每档最多 16 块），生成器、任务反复建又放时
// 不再每次进分配器（2026-12-13 量的：经 Gpa 要一块、放一块约 12 ns，一个只产 3 个值的生成器整个用一次约 30 ns）。
// 代替 plan.md 原来想的“当场消费的生成器帧放在调用方的栈上”（自己定的）：那个只管当场 for 的生成器、跨模块还要导出帧的大小，
// 这个对所有协程都管用。任务换了线程跑完，帧放进那个线程的缓存也行（每档有上限，满了还给 Gpa）；线程退出时缓存里的不还
// （一个线程最多 32 档 × 16 块）。开消毒器时不缓存：放掉的帧马上还回去，ASan 查得到用了已经放掉的帧
const cache_classes = 32;
const cache_depth = 16;

const CacheNode = struct { next: ?*CacheNode };

const FrameCache = struct {
    heads: [cache_classes]?*CacheNode = #zero([cache_classes]?*CacheNode),
    counts: [cache_classes]u8 = #zero([cache_classes]u8),
};

threadlocal var frame_cache: FrameCache = .{};

// 生成器：async fn 返回它、体里 yield 出 T。编译器认的约定（不认名字）：第一个字段是协程的句柄、有 pub const Yield = T
pub const Gen(T: type) = struct {
    handle: *anyopaque,

    pub const Yield = T;

    // 跑到下一个 yield、给出那个值；体跑完了是 null
    pub fn next(self: *Self) ?T {
        if (#coro_done(self.handle)) return null;
        #coro_resume(self.handle);
        if (#coro_done(self.handle)) return null;
        return #coro_promise(self.handle, T).*;
    }

    // 放掉帧（挂起着的先跑它登记的 defer）
    pub fn deinit(self: *Self) void {
        #coro_destroy(self.handle);
    }
};

// T 是不是任务（co.Task(X)：有句柄字段、有 run）。io.Group / io.future / Evented.run 收 async fn 时靠它分开写：
// 条件里写 comptime co.is_task(T)（编译期算，另一支不查）
pub fn is_task(T: type) bool {
    if (#type_kind(T) == .struct_) {
        return #has_field(T, "handle") and #has_method(T, "run");
    } else {
        return false;
    }
}

// 任务的结果类型（co.Task(X) 的 X）
pub fn TaskOutput(T: type) type {
    return T.Output;
}

// 任务的 promise（编译器认的布局：字段 0 是结果、字段 1 是等它的协程）
pub const TaskPromise(T: type) = struct {
    result: T,
    waiter: ?*anyopaque,
};

// 任务：async fn 返回它、体里 return T、里面可以 await 别的任务。编译器认的约定：第一个字段是句柄、
// 有 pub const Output = T 和 pub const Promise（上面那个布局）
pub const Task(T: type) = struct {
    handle: *anyopaque,

    pub const Output = T;
    pub const Promise = TaskPromise(T);

    // 不在 async fn 里时：就地跑完它、拿结果、放掉帧（async fn 里写 await t）。里面 await 的 IO 操作在有栈协程里停协程、
    // 别处阻塞地做，都不挂起帧；要并发地跑交给 io.Group / io.future
    @releases
    pub fn run(self: *Self) T {
        #coro_resume(self.handle);
        if (!#coro_done(self.handle)) #panic("co.Task.run: the task suspended on something only an event loop can resume (spawn it with io.Group / io.future instead)");
        defer #coro_destroy(self.handle);
        if (T == void) {
            return;
        } else {
            return #coro_promise(self.handle, TaskPromise(T)).result;
        }
    }

    // 不要它的结果了：放掉帧（没开始的就不跑了）
    pub fn deinit(self: *Self) void {
        #coro_destroy(self.handle);
    }
};

//*
异步序列：async fn 返回它、体里既 yield 出 T 又 await 别的任务、return; 结束。在任务 / 流里用 for await (s) |x| 接
（yield 时对称转移回等它的），不在 async fn 里用 next() / for 一个个拿。编译器认的约定：第一个字段是句柄、
有 pub const Item = T 和 pub const Promise（字段 0 放最近 yield 的值、字段 1 是等它的协程）
*//
pub const Stream(T: type) = struct {
    handle: *anyopaque,

    pub const Item = T;
    pub const Promise = TaskPromise(T);

    // 不在 async fn 里：跑到下一个 yield、给出那个值；做完了是 null（同 Task.run：里面的 await 就地做完）
    pub fn next(self: *Self) ?T {
        if (#coro_done(self.handle)) return null;
        #coro_resume(self.handle);
        if (#coro_done(self.handle)) return null;
        return #coro_promise(self.handle, TaskPromise(T)).result;
    }

    // 放掉帧（挂起着的先跑它登记的 defer）
    pub fn deinit(self: *Self) void {
        #coro_destroy(self.handle);
    }
};

// ---------------------------------------------------------------- 有栈协程

extern fn bs_stack_alloc(size: *usize) ?[*]u8;
extern fn bs_stack_free(lo: [*]u8, size: usize) void;
extern fn bs_ctx_make(lo: [*]u8, size: usize, f: *fn (?*anyopaque) void, arg: ?*anyopaque) ?*anyopaque;
extern fn bs_ctx_switch(from: *?*anyopaque, to: ?*anyopaque) void;

// 让出的函数都返回它：协程被取消时是 error.canceled，一路 try 出去
pub const Error = error{canceled};

pub const Options = struct {
    stack_size: usize = 56 * 1024, // 能用的栈（取整到页；另外有一页保护页）
};

const State = enum(u8) { created, running, suspended, done };

// 不分返回类型的有栈协程（在交接的那一块的最前面）：Coroutine(R) 包着它；调度器（事件版 Io）直接管一群它
pub const Fiber = struct {
    sp: ?*anyopaque, // 它挂起时的栈顶
    back: ?*anyopaque, // resume 它的那边的栈顶
    outer: ?*Fiber, // resume 它之前的当前协程（协程里再 resume 别的）
    prof_name: ?[*:0]const u8 = null, // --profile 时报给 Tracy 的纤程名字（第一次切进去时取）
    lo: [*]u8, // 栈（bs_stack_alloc 给的）
    size: usize,
    state: State,
    canceled: bool,
    sched: ?*anyopaque, // 调度器私用（事件版 Io：停下来等的时候指向“在等什么”的记录，取消时照它撤）
    owner: usize, // 创建它的线程（那个线程的 thread_mark 的地址）：协程绑在这个线程上
    // --sanitize=address：它自己的假栈（ASan 的 detect_stack_use_after_return）、resume 它的那边的栈（切回去时告诉 ASan）
    asan_fake: ?*anyopaque = null,
    back_lo: ?[*]const u8 = null,
    back_size: usize = 0,

    // 跑到它下一次让出或者做完（做完了、正在跑的再 resume 会 panic；debug 档在别的线程上 resume 也 panic）
    pub fn resume(self: *Fiber) void {
        if (self.state == .done) #panic("co: resumed a finished coroutine");
        if (self.state == .running) #panic("co: resumed a running coroutine (from inside itself?)");
        if (builtin.mode == .debug and self.owner != #int_from_ptr(&thread_mark))
            #panic("co: resumed a coroutine on another thread (a coroutine stays on the thread that made it: its thread-locals and the current coroutine are per thread)");
        switch_in(self);
    }

    pub fn is_done(self: *const Fiber) bool {
        return self.state == .done;
    }

    // 取消：叫醒它，它正在等的让出返回 error.canceled（没开始的就不跑了）
    pub fn cancel(self: *Fiber) void {
        if (self.state == .done) return;
        self.canceled = true;
        if (self.state == .created) {
            self.state = .done;
            return;
        }
        if (self.state == .suspended) switch_in(self);
    }

    // 放掉栈（连着放在上面的交接的一块）：还挂着就先取消（defer 照跑）；取消了还不做完是错（panic）
    pub fn destroy(self: *Fiber) void {
        if (self.state == .running) #panic("co: destroyed a running coroutine");
        self.cancel();
        if (self.state != .done) #panic("co: a coroutine was canceled but kept going (an error.canceled was swallowed?)");
        bs_stack_free(self.lo, self.size);
    }
};

threadlocal var current_fiber: ?*Fiber = null;

// 认线程用：每个线程一份，地址各不相同（比问系统的线程编号省一次系统调用）
threadlocal var thread_mark: u8 = 0;

// 测试里协程 panic 以后运行时跳回测试框架时调（运行时里是弱符号）：那个协程不会再跑了，当前协程清掉
export fn bs_co_after_panic() void {
    current_fiber = null;
}

// 切栈时告诉 AddressSanitizer（compiler-rt 的 common_interface_defs.h 的协议）：切走前 start（要去的栈的范围、存下自己的假栈），
// 切回来后 finish（取回假栈、拿到从哪个栈切过来的）。不开 ASan 时条件编译期就知道，什么都不生成
fn switch_in(f: *Fiber) void {
    const outer = current_fiber;
    f.outer = outer;
    current_fiber = f;
    f.state = .running;
    if (builtin.profile) { // Tracy 的纤程：协程里的区段跨过让出也各算各的；回来时回到 resume 它的那个（协程里 resume 的）或者线程自己
        if (f.prof_name == null) f.prof_name = prof.fiber_name();
        prof.fiber_enter(f.prof_name.?);
    }
    defer if (builtin.profile) {
        if (outer) |o| prof.fiber_enter(o.prof_name.?) else prof.fiber_leave();
    };
    if (builtin.sanitize == .address) {
        var fake: ?*anyopaque = null;
        __sanitizer_start_switch_fiber(&fake, f.lo, f.size);
        bs_ctx_switch(&f.back, f.sp);
        __sanitizer_finish_switch_fiber(fake, null, null);
    } else {
        bs_ctx_switch(&f.back, f.sp);
    }
}

fn switch_out(f: *Fiber, to: State) void {
    f.state = to;
    current_fiber = f.outer;
    if (builtin.sanitize == .address) {
        // 做完了不再回来：不存假栈（ASan 放掉它）
        const save: ?*?*anyopaque = if (to == .done) null else &f.asan_fake;
        __sanitizer_start_switch_fiber(save, f.back_lo, f.back_size);
        bs_ctx_switch(&f.sp, f.back);
        __sanitizer_finish_switch_fiber(f.asan_fake, &f.back_lo, &f.back_size); // 又被 resume：记下这回是从哪个栈切过来的
    } else {
        bs_ctx_switch(&f.sp, f.back);
    }
}

extern fn __sanitizer_start_switch_fiber(fake_stack_save: ?*?*anyopaque, bottom: ?[*]const u8, size: usize) void;
extern fn __sanitizer_finish_switch_fiber(fake_stack_save: ?*anyopaque, bottom_old: ?*?[*]const u8, size_old: ?*usize) void;

// 让出：回到 resume 它的地方，下次 resume 从这里接着跑。被取消了返回 error.canceled（取消以后再让出也是）
pub fn yield_now() Error!void {
    const f = current_fiber orelse #panic("co.yield_now: not inside a coroutine");
    if (f.canceled) return error.canceled;
    switch_out(f, .suspended);
    if (f.canceled) return error.canceled;
}

// 让出 n 次（按帧推进的脚本：每帧 resume 一次）
pub fn wait_frames(n: u32) Error!void {
    for (0..n) |_| try yield_now();
}

// 现在在不在有栈协程里
pub fn in_coroutine() bool {
    return current_fiber != null;
}

// 现在跑着的有栈协程（不在协程里是空）
pub fn current() ?*Fiber {
    return current_fiber;
}

// 给调度器用的让出：不看取消（等的 IO 还在飞时不能提前回来，不然内核往已经用作别的的栈上写）
pub fn park() void {
    const f = current_fiber orelse #panic("co.park: not inside a coroutine");
    switch_out(f, .suspended);
}

// 交接的一块（放在栈的最上面）：Fiber 在最前面、结果、函数和参数
const Block(F: type, A: type, R: type) = struct {
    fiber: Fiber,
    result: R,
    f: F,
    args: A,

    // 协程的入口（运行时的跳板调的，不返回）：跑完就切回去、不再回来
    fn entry(p: ?*anyopaque) void {
        const self = p.? as *Self;
        if (builtin.sanitize == .address) __sanitizer_finish_switch_fiber(null, &self.fiber.back_lo, &self.fiber.back_size); // 第一次切进来
        if (R == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
        }
        switch_out(&self.fiber, .done);
        #panic("co: a finished coroutine was resumed");
    }
};

// 有栈协程；R 是函数的返回值（让出的函数一般是 co.Error!void）
pub const Coroutine(R: type) = struct {
    fiber: ?*Fiber, // deinit 以后是 null
    out: *R,

    // 跑到它下一次让出或者做完（做完了、正在跑的再 resume 会 panic）
    pub fn resume(self: *Self) void {
        const f = self.fiber orelse #panic("co.Coroutine.resume: already released");
        f.resume();
    }

    pub fn is_done(self: *const Self) bool {
        const f = self.fiber orelse return true;
        return f.is_done();
    }

    // 做完以后的返回值
    pub fn result(self: *const Self) R {
        if (!self.is_done()) #panic("co.Coroutine.result: it hasn't finished");
        return self.out.*;
    }

    // 取消：叫醒它，它正在等的让出返回 error.canceled（没开始的就不跑了）
    pub fn cancel(self: *Self) void {
        if (self.fiber) |f| f.cancel();
    }

    // 放掉栈：还挂着就先取消（defer 照跑）；取消了还不做完是错（panic）
    pub fn deinit(self: *Self) void {
        const f = self.fiber orelse return;
        self.fiber = null;
        f.destroy();
    }

    // 交出栈：之后由拿到的一方 destroy（调度器用），这个句柄不再管它
    @releases
    pub fn into_fiber(self: *Self) *Fiber {
        const f = self.fiber orelse #panic("co.Coroutine.into_fiber: already released");
        self.fiber = null;
        return f;
    }
};

// 起一个有栈协程跑 f(args…)（args 是元组，按值拷进去）；先不跑，第一次 resume() 才开始
pub fn spawn(opts: Options, f: $F, args: $A) mem.Error!Coroutine(#return_type(F)) {
    const block_size = #size_of(Block(F, A, #return_type(F)));
    var size = opts.stack_size + block_size + 64;
    const lo = bs_stack_alloc(&size) orelse return error.out_of_memory;
    // 交接的一块放在最上面（按 64 对齐），下面是栈
    const at = (#int_from_ptr(lo) + size - block_size) & ~(63 as usize);
    const b = #ptr_from_int(*Block(F, A, #return_type(F)), at);
    b.fiber = .{ .sp = null, .back = null, .outer = null, .lo, .size, .state = .created, .canceled = false, .sched = null, .owner = #int_from_ptr(&thread_mark) };
    b.f = f;
    b.args = args;
    b.fiber.sp = bs_ctx_make(lo, at - #int_from_ptr(lo), Block(F, A, #return_type(F)).entry, b);
    return .{ .fiber = &b.fiber, .out = &b.result };
}

fn call_raw(start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    start(ctx);
}

// 起一个不分类型的有栈协程跑 start(ctx)（调度器用；做完以后 destroy 它）
pub fn spawn_raw(opts: Options, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) mem.Error!*Fiber {
    var c = try spawn(opts, call_raw, .{ start, ctx });
    return c.into_fiber();
}
